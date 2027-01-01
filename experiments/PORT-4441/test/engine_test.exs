defmodule EngineTest do
  use ExUnit.Case

  setup_all do
    {:ok, settings} = KZG.load_trusted_setup(Sample.setup_path(), 0)
    {:ok, settings: settings, rows: Sample.rows(3, settings)}
  end

  # One thread per pool, so the tests can decide what is waiting and what is running.
  defp engine(name, opts \\ []) do
    start_supervised!(
      {KZG.Engine, [name: name, trusted_setup: Sample.setup_path(), express: 1, bulk: 1] ++ opts},
      id: name
    )

    name
  end

  # Keeps the thread of a pool busy for a few hundred milliseconds.
  defp occupy(name, rows, priority) do
    {:ok, job} = KZG.Engine.async(name, :compute_cells_and_kzg_proofs, {hd(rows).blob}, priority: priority)
    Process.sleep(30)
    job
  end

  defp mixed_requests(rows) do
    good = for i <- 0..19, do: Sample.column(rows, i)
    {c, i, cells, p} = Sample.column(rows, 5)
    wrong = {c, i, Enum.reverse(cells), p}
    bad_point = {[:binary.copy(<<0x55>>, 48) | tl(c)], i, cells, p}
    short_cell = {c, i, [<<0>> | tl(cells)], p}
    lengths = {tl(c), i, cells, p}
    not_list = {c, i, :nope, p}
    bad_index = {c, [-1 | tl(i)], cells, p}
    range = {c, [128 | tl(i)], cells, p}
    empty = {[], [], [], []}

    (good ++ [wrong, bad_point, short_cell, lengths, not_list, bad_index, range, empty, wrong])
    |> Enum.with_index()
    |> Enum.sort_by(fn {_, n} -> :erlang.phash2({n, 3}) end)
    |> Enum.map(&elem(&1, 0))
  end

  test "requests merged into one batch still get their own answers", %{rows: rows, settings: settings} do
    name = engine(:merged)
    blocker = occupy(name, rows, :normal)
    requests = mixed_requests(rows)
    jobs = for r <- requests, do: elem(KZG.Engine.async(name, :verify_cell_kzg_proof_batch, r), 1)

    for {request, job} <- Enum.zip(requests, jobs) do
      expected = apply(KZG, :verify_cell_kzg_proof_batch, Tuple.to_list(request) ++ [settings])
      assert KZG.Engine.await(job) == expected
    end

    assert {:ok, _, _} = KZG.Engine.await(blocker)
    info = KZG.Engine.info(name)
    assert info.merged_jobs == length(requests)
    assert info.failed_batches == 1
    # The blocker, the merged call, and one check for each request that was well formed.
    assert info.library_calls == 2 + length(requests) - 4
  end

  test "the Elixir batcher gives the same answers", %{rows: rows, settings: settings} do
    start_supervised!({KZG.Batcher, name: :batcher, trusted_setup: Sample.setup_path(), concurrency: 1})
    spawn(fn -> KZG.Batcher.recover_many([{Enum.to_list(0..63), half(hd(rows))}], :batcher) end)
    Process.sleep(30)
    requests = mixed_requests(rows)

    answers =
      requests
      |> Task.async_stream(&apply(KZG.Batcher, :verify_cell_kzg_proof_batch, Tuple.to_list(&1) ++ [:batcher]),
        max_concurrency: 100,
        timeout: :infinity
      )
      |> Enum.map(&elem(&1, 1))

    for {request, answer} <- Enum.zip(requests, answers) do
      assert answer == apply(KZG, :verify_cell_kzg_proof_batch, Tuple.to_list(request) ++ [settings])
    end

    assert KZG.Batcher.info(:batcher).merged_jobs > 0
  end

  test "the Elixir batcher keeps a scheduler free, and drops late and orphaned requests", %{rows: rows} do
    batcher = start_supervised!({KZG.Batcher, name: :limits, trusted_setup: Sample.setup_path(), concurrency: 2, bulk: 1})
    row = {Enum.to_list(0..63), half(hd(rows))}
    rebuilding = Task.async(fn -> KZG.Batcher.recover_many([row, row], :limits) end)
    Process.sleep(30)
    assert %{free: 1, bulk_free: 0} = :sys.get_state(batcher)

    # The free slot answers while the first blob is still being rebuilt.
    assert apply(KZG.Batcher, :verify_cell_kzg_proof_batch, Tuple.to_list(Sample.column(rows, 3)) ++ [:limits]) == {:ok, true}
    assert Task.yield(rebuilding, 0) == nil

    {indices, cells} = row
    assert KZG.Batcher.recover_cells_and_kzg_proofs(indices, cells, :limits, timeout: 20) == {:error, :timeout}
    orphan = spawn(fn -> KZG.Batcher.recover_cells_and_kzg_proofs(indices, cells, :limits) end)
    Process.sleep(20)
    Process.exit(orphan, :kill)

    expected = {:ok, Tuple.to_list(hd(rows).cells), Tuple.to_list(hd(rows).proofs)}
    assert Task.await(rebuilding, :infinity) == [expected, expected]
    assert KZG.Batcher.recover_cells_and_kzg_proofs(indices, cells, :limits) == expected
    # One verification and three reconstructions: the late and the orphaned one never reached the library.
    assert KZG.Batcher.info(:limits).library_calls == 4
    refute_received _
  end

  test "urgent requests overtake waiting ones", %{rows: rows} do
    name = engine(:urgent)
    occupy(name, rows, :normal)
    slow = for _ <- 1..2, do: elem(KZG.Engine.async(name, :blob_to_kzg_commitment, {hd(rows).blob}), 1)
    {:ok, urgent} = KZG.Engine.async(name, :blob_to_kzg_commitment, {hd(rows).blob}, priority: :urgent)
    order = for _ <- 1..4, do: receive(do: ({job, _} -> job))
    assert Enum.drop(order, 1) == [urgent | slow]
  end

  test "a timeout cancels the work and leaves no stray message", %{rows: rows, settings: settings} do
    name = engine(:timeout)
    occupy(name, rows, :bulk) |> KZG.Engine.cancel()
    row = {Enum.to_list(0..63), half(hd(rows))}
    assert KZG.Engine.recover_many([row, row, row], name, timeout: 20) == List.duplicate({:error, :timeout}, 3)

    # The same thread answers again, and only the abandoned jobs were skipped.
    {:ok, commitment} = KZG.blob_to_kzg_commitment(hd(rows).blob, settings)
    assert KZG.Engine.blob_to_kzg_commitment(hd(rows).blob, name, priority: :bulk) == {:ok, commitment}
    refute_received _
    assert KZG.Engine.info(name).dropped == 3
  end

  test "cancelling at any moment never leaves a message behind", %{rows: rows} do
    name = engine(:race)
    r = List.first(rows)

    for delay <- 0..60 do
      {:ok, job} = KZG.Engine.async(name, :verify_kzg_proof, {r.commitment, <<0::256>>, <<0::256>>, elem(r.proofs, 0)})
      :timer.sleep(rem(delay, 6))
      assert KZG.Engine.cancel(job) == :ok
      refute_received _
    end
  end

  test "work of a dead process is dropped", %{rows: rows} do
    name = engine(:death)
    blocker = occupy(name, rows, :bulk)

    {pid, ref} =
      spawn_monitor(fn ->
        for _ <- 1..10, do: KZG.Engine.async(name, :compute_cells_and_kzg_proofs, {hd(rows).blob})
        Process.sleep(:infinity)
      end)

    Process.sleep(20)
    assert KZG.Engine.info(name).queued_bulk == 10
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    assert {:ok, _, _} = KZG.Engine.await(blocker)
    assert {:ok, _} = KZG.Engine.blob_to_kzg_commitment(hd(rows).blob, name, priority: :bulk)
    assert %{dropped: 10, jobs: 2} = KZG.Engine.info(name)
  end

  test "a full lane answers :busy", %{rows: rows} do
    name = engine(:full, max_queue: 2)
    occupy(name, rows, :bulk)
    results = for _ <- 1..4, do: KZG.Engine.async(name, :compute_cells, {hd(rows).blob})
    assert [{:ok, _}, {:ok, _}, {:error, :busy}, {:error, :busy}] = results
  end

  test "callers get an answer when the engine goes away", %{rows: rows} do
    for how <- [:stop, :kill] do
      {:ok, pid} =
        GenServer.start(KZG.Engine, [name: how, trusted_setup: Sample.setup_path(), express: 1, bulk: 1], name: how)

      blocker = occupy(how, rows, :bulk)
      {:ok, waiting} = KZG.Engine.async(how, :compute_cells, {hd(rows).blob})
      if how == :stop, do: GenServer.stop(pid), else: Process.exit(pid, :kill)
      assert {:ok, _, _} = KZG.Engine.await(blocker, 5000)
      assert KZG.Engine.await(waiting, 5000) == {:error, :engine_stopped}
      if how == :kill, do: assert(KZG.Engine.compute_cells(hd(rows).blob, how) == {:error, :engine_stopped})
    end
  end

  test "arguments that hold the engine itself do not deadlock it", %{rows: rows} do
    path = Sample.setup_path()
    {:ok, native} = Task.async(fn -> KZG.Engine.Native.new(path, 0, 1, 1, 0, 16, 256) end) |> Task.await(:infinity)
    # The owner is gone, so this engine is stopped; the argument now holds one of the last references to it.
    assert KZG.Engine.Native.submit(native, :blob_to_kzg_commitment, {native}, 1, -1) == {:error, :engine_stopped}

    {:ok, live} = KZG.Engine.Native.new(path, 0, 1, 1, 0, 16, 256)
    jobs = for _ <- 1..8, do: KZG.Engine.Native.submit(live, :blob_to_kzg_commitment, {live}, 1, -1)
    for job <- jobs, do: assert(KZG.Engine.await(job, 5000) == {:error, :blob_not_binary})
    assert {:ok, _} = KZG.Engine.await(KZG.Engine.Native.submit(live, :blob_to_kzg_commitment, {hd(rows).blob}, 1, -1))
  end

  test "bad setup files are reported" do
    Process.flag(:trap_exit, true)
    assert {:error, :failed_to_open_file} = KZG.Engine.start_link(name: :bad, trusted_setup: "/nonexistent")
    assert {:error, :kzg_badargs} = KZG.Engine.start_link(name: :bad, trusted_setup: __ENV__.file)
  end

  defp half(row), do: for(i <- 0..63, do: elem(row.cells, i))
end
