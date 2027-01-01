# mix run bench/demo.exs
# An unrelated process with a 60,000 entry map updates it 100 times a second while the VM rebuilds eight blobs.
setup = System.get_env("CKZG_DIR", Path.expand("../../../lib/voltaire/lib/c-kzg-4844", __DIR__)) |> Path.join("src/trusted_setup.txt")
{:ok, settings} = KZG.load_trusted_setup(setup, 0)
{:ok, _} = KZG.Engine.start_link(name: Demo, trusted_setup: setup)

:rand.seed(:exsss, {1, 2, 3})
blob = for _ <- 1..4096, into: <<>>, do: <<0, :rand.bytes(31)::binary>>
{:ok, cells, proofs} = KZG.compute_cells_and_kzg_proofs(blob, settings)
rows = List.duplicate({Enum.to_list(64..127), Enum.drop(cells, 64)}, 8)

worst = fn work ->
  me = self()

  pid =
    spawn_link(fn ->
      loop = fn loop, state, worst ->
        {us, state} = :timer.tc(fn -> Enum.reduce(1..1000, state, &Map.put(&2, &1, make_ref())) end)
        receive(do: (:stop -> send(me, {:worst, max(us, worst)})), after: (10 -> loop.(loop, state, max(us, worst))))
      end

      loop.(loop, Map.new(1..60_000, &{&1, &1}), 0)
    end)

  Process.sleep(200)
  {us, results} = :timer.tc(work)
  send(pid, :stop)
  true = Enum.all?(results, &(&1 == {:ok, cells, proofs}))
  stall = receive(do: ({:worst, w} -> w))
  "#{div(us, 1000)} ms; slowest update of the unrelated process: #{Float.round(stall / 1000, 1)} ms"
end

stock = fn limit ->
  fn ->
    rows
    |> Task.async_stream(fn {i, c} -> KZG.recover_cells_and_kzg_proofs(i, c, settings) end, max_concurrency: limit, timeout: :infinity)
    |> Enum.map(&elem(&1, 1))
  end
end

dirty = :erlang.system_info(:dirty_cpu_schedulers_online)
IO.puts("no KZG work, just waiting:              " <> worst.(fn -> Process.sleep(1500) && [] end))
IO.puts("8 blobs, stock NIF:                     " <> worst.(stock.(dirty)))
IO.puts("8 blobs, stock NIF, one scheduler free: " <> worst.(stock.(max(dirty - 1, 1))))
IO.puts("8 blobs, engine:                        " <> worst.(fn -> KZG.Engine.recover_many(rows, Demo) end))
