# mix run bench/soak.exs
# What a request costs on a normal scheduler, whether memory comes back, and what a killed engine does to the VM.
setup = System.fetch_env!("CKZG_DIR") |> Path.join("src/trusted_setup.txt")
rss = fn -> Regex.run(~r/VmRSS:\s+(\d+)/, File.read!("/proc/self/status")) |> List.last() |> String.to_integer() |> div(1024) end
{:ok, _} = KZG.Engine.start_link(name: :soak, trusted_setup: setup, max_queue: 100_000)
zero = {<<0xC0, 0::376>>, <<0::16384>>}

args = fn n ->
  {c, x} = zero
  {List.duplicate(c, n), for(i <- 0..(n - 1), do: rem(i, 128)), List.duplicate(x, n), List.duplicate(c, n)}
end

for n <- [21, 128, 2688] do
  a = args.(n)

  us =
    for _ <- 1..200 do
      {us, {:ok, job}} = :timer.tc(fn -> KZG.Engine.async(:soak, :verify_cell_kzg_proof_batch, a, priority: :bulk) end)
      KZG.Engine.cancel(job)
      us
    end
    |> Enum.sort()

  IO.puts("submit #{n} cells: median #{Enum.at(us, 100)} us, p99 #{Enum.at(us, 197)} us, max #{List.last(us)} us")
end

one = args.(1)
small = fn count ->
  1..count
  |> Task.async_stream(fn _ -> {:ok, true} = KZG.Engine.verify_cell_kzg_proof_batch(elem(one, 0), elem(one, 1), elem(one, 2), elem(one, 3), :soak) end, max_concurrency: 256)
  |> Stream.run()
end

small.(5_000)
before = {rss.(), :erlang.memory(:total)}
small.(20_000)
:erlang.garbage_collect()
IO.puts("20000 requests: rss #{rss.() - elem(before, 0)} MB, erlang:memory #{div(:erlang.memory(:total) - elem(before, 1), 1024)} KB")
IO.inspect(KZG.Engine.info(:soak) |> Map.take([:jobs, :library_calls, :merged_jobs, :dropped, :setup_bytes]))

cycle = fn how ->
  {:ok, pid} = GenServer.start(KZG.Engine, [name: :cycle, trusted_setup: setup, precompute: 8], name: :cycle)
  ref = Process.monitor(pid)
  if how == :stop, do: GenServer.stop(pid), else: Process.exit(pid, :kill)
  receive(do: ({:DOWN, ^ref, _, _, _} -> :ok))
end

cycle.(:stop)
start = rss.()
for _ <- 1..4, do: cycle.(:stop)
for _ <- 1..4, do: cycle.(:kill)
:persistent_term.erase({KZG.Engine, :cycle})
Process.sleep(500)
IO.puts("8 engines started and ended (#{div(KZG.Engine.info(:soak).setup_bytes, 1_000_000)} MB at precompute 0, about 96 MB at 8): rss #{rss.() - start} MB")
