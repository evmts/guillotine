# One PeerDAS slot on a node that does other work too. See README.md for the commands.
#
#   slot    reconstruct every blob from half of its cells while column sidecars keep arriving, one process each
#   burst   128 columns arrive at once, 0, 1, 13 or all of them invalid
#
# Three probes run beside the slot, on an open schedule, so a stall delays every tick that falls into it:
#   heap    a process with a heap above 1 MB that updates a map (such heaps are collected on dirty CPU schedulers)
#   ping    a small process that only wakes up
#   urgent  verification of a single blob proof
defmodule Slot do
  @blobs String.to_integer(System.get_env("BLOBS", "21"))
  @columns String.to_integer(System.get_env("COLUMNS", "64"))
  @gap String.to_integer(System.get_env("GAP_MS", "20"))

  # ---- the systems under test: {recover_all, verify_column, verify_blob}

  def system(:naive, s), do: stock(s, @blobs)
  def system(:stock, s), do: stock(s, System.schedulers_online())
  def system(:stock_spare, s), do: stock(s, max(:erlang.system_info(:dirty_cpu_schedulers_online) - 1, 1))
  def system(name, _), do: system(name)

  defp system(name) do
    mod = if name in [:batcher, :batcher_iso, :batcher_wide], do: KZG.Batcher, else: KZG.Engine

    {&mod.recover_many(&1, name),
     fn {c, i, x, p} -> mod.verify_cell_kzg_proof_batch(c, i, x, p, name) end,
     fn b, c, p -> mod.verify_blob_kzg_proof(b, c, p, name, priority: :urgent) end}
  end

  defp stock(s, concurrency) do
    {fn rows ->
       Task.async_stream(rows, fn {i, c} -> KZG.recover_cells_and_kzg_proofs(i, c, s) end,
         max_concurrency: concurrency,
         timeout: :infinity
       )
       |> Enum.map(&elem(&1, 1))
     end, fn {c, i, x, p} -> KZG.verify_cell_kzg_proof_batch(c, i, x, p, s) end,
     fn b, c, p -> KZG.verify_blob_kzg_proof(b, c, p, s) end}
  end

  def start(name, setup) when name in [:batcher, :batcher_iso] do
    dirty = :erlang.system_info(:dirty_cpu_schedulers_online)
    limits = if name == :batcher, do: [], else: [concurrency: max(dirty - 1, 1), bulk: max(dirty - 2, 1)]
    {:ok, _} = KZG.Batcher.start_link([name: name, trusted_setup: setup, precompute: 8] ++ limits)
  end

  # For a VM started with more dirty CPU schedulers than cores: one reconstruction per core, the rest stay free.
  def start(:batcher_wide, setup) do
    cores = :erlang.system_info(:logical_processors_available)
    limits = [concurrency: :erlang.system_info(:dirty_cpu_schedulers_online) - 1, bulk: cores]
    {:ok, _} = KZG.Batcher.start_link([name: :batcher_wide, trusted_setup: setup, precompute: 8] ++ limits)
  end

  def start(:engine, setup), do: KZG.Engine.start_link(name: :engine, trusted_setup: setup, precompute: 8)

  # The engine without its OS priorities: shows how much of the result comes from them.
  def start(:engine_flat, setup),
    do: KZG.Engine.start_link(name: :engine_flat, trusted_setup: setup, precompute: 8, bulk_nice: 0)

  def start(_, _), do: :ok

  # ---- scenarios

  def slot(name, settings, rows) do
    {recover, verify, verify_blob} = system(name, settings)
    half = for r <- rows, do: {Enum.to_list(0..63), for(i <- 0..63, do: elem(r.cells, i))}
    columns = for i <- 0..(@columns - 1), do: column(rows, i + 64)
    first = hd(rows)
    probes = start_probes(fn -> {:ok, true} = verify_blob.(first.blob, first.commitment, first.proof) end)
    Process.sleep(100)

    t0 = now()

    arrivals =
      for {column, n} <- Enum.with_index(columns) do
        Task.async(fn ->
          due = t0 + n * @gap * 1000
          sleep_until(due)
          {:ok, true} = verify.(column)
          now() - due
        end)
      end

    results = recover.(half)
    recovered = now() - t0
    latencies = Task.await_many(arrivals, :infinity)
    total = now() - t0
    probe = stop_probes(probes)

    # Correctness is part of the measurement.
    for {r, result} <- Enum.zip(rows, results),
        do: {:ok, r.cells, r.proofs} == {elem(result, 0), List.to_tuple(elem(result, 1)), List.to_tuple(elem(result, 2))} || raise("wrong recovery")

    Map.merge(probe, %{recover_ms: recovered / 1000, slot_ms: total / 1000, column: stats(latencies)})
  end

  def idle(ms) do
    probes = start_probes(fn -> :ok end)
    Process.sleep(ms)
    stop_probes(probes)
  end

  def burst(name, settings, rows, invalid) do
    {_, verify, _} = system(name, settings)

    requests =
      for i <- 0..127 do
        {c, ix, x, p} = column(rows, i)
        # Spread the invalid ones: every 128/invalid-th column gets its proofs from the wrong blobs.
        bad = invalid > 0 and rem(i, div(128, invalid)) == 0 and div(i, div(128, invalid)) < invalid
        {{c, ix, x, if(bad, do: Enum.reverse(p), else: p)}, not bad}
      end

    parent = self()

    pids =
      for {request, expected} <- requests do
        spawn_link(fn ->
          receive do: (:go -> :ok)
          t = now()
          {:ok, ^expected} = verify.(request)
          send(parent, {:done, now() - t})
        end)
      end

    t0 = now()
    Enum.each(pids, &send(&1, :go))
    latencies = for _ <- pids, do: receive(do: ({:done, t} -> t))
    %{burst_ms: (now() - t0) / 1000, latency: stats(latencies)}
  end

  # ---- probes

  defp start_probes(urgent) do
    heap = fn state -> Enum.reduce(1..1000, state, fn k, m -> Map.put(m, k, {k, make_ref()}) end) end

    [
      heap: probe(10, Map.new(1..60_000, &{&1, {&1, &1}}), heap),
      ping: probe(2, nil, & &1),
      urgent: probe(100, nil, fn _ -> urgent.() end)
    ]
  end

  defp probe(period, state, fun) do
    spawn_link(fn -> tick(now() + 50_000, period * 1000, state, fun, []) end)
  end

  defp tick(due, period, state, fun, acc) do
    sleep_until(due)
    state = fun.(state)
    acc = [now() - due | acc]

    receive do
      {:stop, from} -> send(from, {self(), acc})
    after
      0 -> tick(due + period, period, state, fun, acc)
    end
  end

  defp stop_probes(probes) do
    for {name, pid} <- probes, into: %{} do
      send(pid, {:stop, self()})
      {name, receive(do: ({^pid, latencies} -> stats(latencies)))}
    end
  end

  # ---- helpers

  def column(rows, i) do
    {Enum.map(rows, & &1.commitment), Enum.map(rows, fn _ -> i end), Enum.map(rows, &elem(&1.cells, i)),
     Enum.map(rows, &elem(&1.proofs, i))}
  end

  def rows(settings, cache) do
    if cache && File.exists?(cache) do
      cache |> File.read!() |> :erlang.binary_to_term()
    else
      rows =
        1..@blobs
        |> Task.async_stream(&row(&1, settings), timeout: :infinity, max_concurrency: 2)
        |> Enum.map(&elem(&1, 1))

      if cache, do: File.write!(cache, :erlang.term_to_binary(rows))
      rows
    end
  end

  defp row(n, s) do
    :rand.seed(:exsss, {n, 4441, 7})
    blob = for _ <- 1..4096, into: <<>>, do: <<0, :rand.bytes(31)::binary>>
    {:ok, c} = KZG.blob_to_kzg_commitment(blob, s)
    {:ok, p} = KZG.compute_blob_kzg_proof(blob, c, s)
    {:ok, cells, proofs} = KZG.compute_cells_and_kzg_proofs(blob, s)
    %{blob: blob, commitment: c, proof: p, cells: List.to_tuple(cells), proofs: List.to_tuple(proofs)}
  end

  defp now, do: System.monotonic_time(:microsecond)
  defp sleep_until(due), do: Process.sleep(max(div(due - now() + 999, 1000), 0))

  def stats(us) do
    sorted = Enum.sort(us)
    n = length(sorted)
    at = fn q -> Enum.at(sorted, min(n - 1, trunc(n * q))) / 1000 end
    %{n: n, p50: at.(0.5), p99: at.(0.99), max: List.last(sorted) / 1000}
  end
end

{opts, _} =
  OptionParser.parse!(System.argv(), strict: [scenario: :string, systems: :string, rounds: :integer, out: :string])

setup = System.fetch_env!("CKZG_DIR") |> Path.join("src/trusted_setup.txt")
systems = opts[:systems] |> String.split(",") |> Enum.map(&String.to_atom/1)
{:ok, settings} = KZG.load_trusted_setup(setup, 8)
Enum.each(systems, &Slot.start(&1, setup))
rows = Slot.rows(settings, System.get_env("BENCH_CACHE"))
vm = "schedulers=#{System.schedulers_online()} dirty_cpu=#{:erlang.system_info(:dirty_cpu_schedulers_online)}"
load = fn -> File.read!("/proc/loadavg") |> String.split() |> hd() end
f = fn x -> :erlang.float_to_binary(x * 1.0, decimals: 1) end
line = fn s -> "p50 #{f.(s.p50)} p99 #{f.(s.p99)} max #{f.(s.max)}" end

emit = fn record ->
  if opts[:out], do: File.write!(opts[:out], :erlang.term_to_binary(record) |> Base.encode64() |> Kernel.<>("\n"), [:append])
end

IO.puts("#{vm} blobs=#{length(rows)} rounds=#{opts[:rounds] || 3} load=#{load.()}")

for round <- 1..(opts[:rounds] || 3) do
  # Rotate the order, so that no system always runs first.
  {a, b} = Enum.split(systems, rem(round - 1, length(systems)))

  case opts[:scenario] || "slot" do
    "slot" ->
      i = Slot.idle(1000)
      emit.({:slot, vm, round, :idle, i})
      IO.puts("#{round} idle         heap #{line.(i.heap)} | ping #{line.(i.ping)}")

      for name <- b ++ a do
        r = Slot.slot(name, settings, rows)
        emit.({:slot, vm, round, name, r})

        IO.puts(
          "#{round} #{String.pad_trailing("#{name}", 12)} recover #{f.(r.recover_ms)} slot #{f.(r.slot_ms)} | column #{line.(r.column)} | " <>
            "heap #{line.(r.heap)} | ping #{line.(r.ping)} | urgent #{line.(r.urgent)} | load #{load.()}"
        )
      end

    "burst" ->
      for invalid <- [0, 1, 13, 128], name <- b ++ a do
        r = Slot.burst(name, settings, rows, invalid)
        emit.({:burst, vm, round, {name, invalid}, r})
        IO.puts("#{round} #{String.pad_trailing("#{name}", 12)} invalid=#{invalid} all #{f.(r.burst_ms)} ms | caller #{line.(r.latency)} | load #{load.()}")
      end
  end
end
