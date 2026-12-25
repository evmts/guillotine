defmodule KZG.Batcher do
  @moduledoc """
  The best version of today's design: the stock, unmodified `KZG` NIF behind a scheduler written in Elixir.

  It merges verification requests from different processes, runs urgent requests first, and drops requests whose
  caller died or whose time ran out.

  `:bulk` limits how many reconstructions run at once (default: one less than there are dirty CPU schedulers). A
  running NIF call cannot be interrupted, so the scheduler that stays free is what keeps verification and the garbage
  collection of large heaps going. `:concurrency` limits all calls together (default: every dirty CPU scheduler).
  Lower both by one for the shortest delays, at the price of slower reconstruction.

  Same calling convention as `KZG.Engine`.
  """
  use GenServer

  @lanes [:urgent, :normal, :bulk]
  @bulk [:compute_cells, :compute_cells_and_kzg_proofs, :recover_cells_and_kzg_proofs]
  @verify :verify_cell_kzg_proof_batch

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  def info(server), do: GenServer.call(server, :info)

  def verify_cell_kzg_proof_batch(commitments, indices, cells, proofs, server, opts \\ []),
    do: call(server, @verify, [commitments, indices, cells, proofs], opts)

  def verify_blob_kzg_proof(blob, commitment, proof, server, opts \\ []),
    do: call(server, :verify_blob_kzg_proof, [blob, commitment, proof], opts)

  def recover_cells_and_kzg_proofs(indices, cells, server, opts \\ []),
    do: call(server, :recover_cells_and_kzg_proofs, [indices, cells], opts)

  def recover_many(rows, server, opts \\ []) do
    rows
    |> Task.async_stream(fn {i, c} -> recover_cells_and_kzg_proofs(i, c, server, opts) end,
      max_concurrency: max(length(rows), 1),
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp call(server, fun, args, opts) do
    lane = opts[:priority] || if(fun in @bulk, do: :bulk, else: :normal)
    timeout = opts[:timeout] || :infinity
    GenServer.call(server, {:run, lane, fun, args, timeout}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @impl true
  def init(opts) do
    dirty = :erlang.system_info(:dirty_cpu_schedulers_online)
    concurrency = Keyword.get(opts, :concurrency, dirty)

    with {:ok, settings} <-
           KZG.load_trusted_setup(Keyword.fetch!(opts, :trusted_setup), Keyword.get(opts, :precompute, 0)) do
      {:ok,
       %{
         settings: settings,
         free: concurrency,
         bulk_free: Keyword.get(opts, :bulk, max(dirty - 1, 1)),
         max_cells: Keyword.get(opts, :max_batch_cells, 256),
         lanes: Map.new(@lanes, &{&1, :queue.new()}),
         running: %{},
         calls: 0,
         merged: 0
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state),
    do: {:reply, %{library_calls: state.calls, merged_jobs: state.merged}, state}

  def handle_call({:run, lane, fun, args, timeout}, {pid, _} = from, state) do
    deadline = if timeout != :infinity, do: System.monotonic_time(:millisecond) + timeout
    job = %{fun: fun, args: args, from: from, pid: pid, deadline: deadline, size: size(fun, args)}
    {:noreply, dispatch(update_in(state.lanes[lane], &:queue.in(job, &1)))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    {{lane, _}, running} = Map.pop!(state.running, ref)
    bulk = if lane == :bulk, do: 1, else: 0
    {:noreply, dispatch(%{state | running: running, free: state.free + 1, bulk_free: state.bulk_free + bulk})}
  end

  def handle_info({:calls, n}, state), do: {:noreply, %{state | calls: state.calls + n}}

  defp dispatch(%{free: 0} = state), do: state

  defp dispatch(state) do
    lane = Enum.find(@lanes, &(not :queue.is_empty(state.lanes[&1]) and (&1 != :bulk or state.bulk_free > 0)))

    if lane do
      {jobs, queue} = take(state.lanes[lane], state)
      state = put_in(state.lanes[lane], queue)
      dispatch(if jobs == [], do: state, else: start(jobs, lane, state))
    else
      state
    end
  end

  defp start(jobs, lane, state) do
    {server, settings} = {self(), state.settings}
    {_, ref} = spawn_monitor(fn -> send(server, {:calls, run(jobs, settings)}) end)
    bulk = if lane == :bulk, do: 1, else: 0
    merged = if match?([_, _ | _], jobs), do: length(jobs), else: 0

    %{
      state
      | running: Map.put(state.running, ref, {lane, jobs}),
        free: state.free - 1,
        bulk_free: state.bulk_free - bulk,
        merged: state.merged + merged
    }
  end

  # Takes one job, plus verifications behind it: a fair share for the slots that are free right now.
  defp take(queue, state) do
    case next(queue) do
      {nil, queue} -> {[], queue}
      {%{fun: @verify} = job, queue} -> more(queue, [job], job.size, div(:queue.len(queue), state.free), state)
      {job, queue} -> {[job], queue}
    end
  end

  defp more(queue, jobs, _cells, 0, _state), do: {jobs, queue}

  defp more(queue, jobs, cells, left, state) do
    case next(queue) do
      {%{fun: @verify} = job, rest} when cells + job.size <= state.max_cells ->
        more(rest, [job | jobs], cells + job.size, left - 1, state)

      {nil, rest} ->
        {jobs, rest}

      {job, rest} ->
        {jobs, :queue.in_r(job, rest)}
    end
  end

  defp next(queue) do
    case :queue.out(queue) do
      {:empty, queue} -> {nil, queue}
      {{:value, job}, queue} -> if live?(job), do: {job, queue}, else: next(queue)
    end
  end

  defp live?(job) do
    Process.alive?(job.pid) and (job.deadline == nil or System.monotonic_time(:millisecond) <= job.deadline)
  end

  defp size(@verify, [_, indices, _, _]) when is_list(indices), do: length(indices)
  defp size(_, _), do: 0

  # Runs in its own process; returns how many library calls it needed.
  defp run([_, _ | _] = jobs, settings) do
    # An improper argument must not take the other callers down with it.
    if Enum.all?(jobs, fn job -> Enum.all?(job.args, &is_list/1) end) do
      args = for n <- 0..3, do: Enum.flat_map(jobs, &Enum.at(&1.args, n))

      case apply(KZG, @verify, args ++ [settings]) do
        {:ok, true} ->
          Enum.each(jobs, &GenServer.reply(&1.from, {:ok, true}))
          1

        # Someone in this batch is wrong. One more check each finds out who, whatever the others contain.
        _ ->
          1 + run_each(jobs, settings)
      end
    else
      run_each(jobs, settings)
    end
  end

  defp run(jobs, settings), do: run_each(jobs, settings)

  defp run_each(jobs, settings) do
    Enum.each(jobs, &GenServer.reply(&1.from, apply(KZG, &1.fun, &1.args ++ [settings])))
    length(jobs)
  end
end
