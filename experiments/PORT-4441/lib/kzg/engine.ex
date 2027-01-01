defmodule KZG.Engine do
  @moduledoc """
  KZG operations that run beside the BEAM instead of on its dirty CPU schedulers.

      {:ok, _} = KZG.Engine.start_link(name: MyKZG, trusted_setup: "trusted_setup.txt", precompute: 8)
      {:ok, true} = KZG.Engine.verify_cell_kzg_proof_batch(commitments, indices, cells, proofs, MyKZG)

  The functions have the names, arguments and results of the `KZG` module, with the engine in place of the
  settings and an optional keyword list at the end:

    * `:priority` - `:urgent`, `:normal` or `:bulk`. Reconstruction and proof generation default to `:bulk`, which
      only gets the CPU time that everything else in the VM leaves over. Everything else defaults to `:normal`.
    * `:timeout` - milliseconds to wait. When it passes, the request is cancelled and `{:error, :timeout}` returned.

  Requests from different processes that wait at the same time are verified in one batch; every caller still gets
  the result for its own cells. If the calling process dies, its request is dropped.

  `{:error, :busy}` means that the lane already holds `:max_queue` requests.
  """
  use GenServer

  alias KZG.Engine.Native

  @type server :: atom()
  @opaque job :: reference()
  @lanes %{urgent: 0, normal: 1, bulk: 2}
  @bulk [:compute_cells, :compute_cells_and_kzg_proofs, :recover_cells_and_kzg_proofs]

  @doc """
  Loads the trusted setup and starts the worker threads.

  Options: `:name` and `:trusted_setup` (required), `:precompute` (default 0), `:express` and `:bulk` (threads per
  pool, default one per online scheduler), `:bulk_nice` (0..19, default 10; Linux only), `:max_queue` (requests per
  lane, default 4096) and `:max_batch_cells` (default 256).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "Queue lengths, thread counts, counters and the bytes that the trusted setup occupies outside the VM."
  def info(server), do: Native.info(handle(server))

  # The stock API, one function per operation.
  for {fun, args} <- [
        verify_cell_kzg_proof_batch: [:commitments, :cell_indices, :cells, :proofs],
        blob_to_kzg_commitment: [:blob],
        compute_kzg_proof: [:blob, :z],
        compute_blob_kzg_proof: [:blob, :commitment],
        verify_kzg_proof: [:commitment, :z, :y, :proof],
        verify_blob_kzg_proof: [:blob, :commitment, :proof],
        verify_blob_kzg_proof_batch: [:blobs, :commitments, :proofs],
        compute_cells: [:blob],
        compute_cells_and_kzg_proofs: [:blob],
        recover_cells_and_kzg_proofs: [:cell_indices, :cells]
      ] do
    vars = Enum.map(args, &Macro.var(&1, __MODULE__))
    @doc "Like `KZG.#{fun}/#{length(args) + 1}`."
    def unquote(fun)(unquote_splicing(vars), server, opts \\ []),
      do: call(server, unquote(fun), {unquote_splicing(vars)}, opts)
  end

  @doc """
  Recovers many blobs in parallel. `rows` is a list of `{cell_indices, cells}`; the results come back in order.

  With `:timeout`, the limit covers the whole list, and work that has not finished by then is cancelled.
  """
  def recover_many(rows, server, opts \\ []) do
    limit = expiry(opts[:timeout])
    jobs = for row <- rows, do: async(server, :recover_cells_and_kzg_proofs, row, opts)
    for job <- jobs, do: with({:ok, job} <- job, do: await_until(job, limit))
  end

  @doc "Submits an operation without waiting. The answer arrives as the message `{job, result}`."
  @spec async(server, atom, tuple, keyword) :: {:ok, job} | {:error, atom}
  def async(server, fun, args, opts \\ []) do
    lane = Map.fetch!(@lanes, opts[:priority] || if(fun in @bulk, do: :bulk, else: :normal))

    case Native.submit(handle(server), fun, args, lane, opts[:timeout] || -1) do
      {:error, _} = error -> error
      job -> {:ok, job}
    end
  end

  @doc "Waits for a job started by the calling process. Cancels it when `timeout` passes."
  def await(job, timeout \\ :infinity), do: await_until(job, expiry(timeout))

  @doc """
  Cancels a job of the calling process and removes its answer if that has already arrived.

  Do not cancel a job whose answer you have already received: this would wait for it a second time.
  """
  @spec cancel(job) :: :ok
  def cancel(job) do
    # `false`: a worker has already committed to sending the answer, so this receive always ends.
    unless Native.cancel(job), do: receive(do: ({^job, _} -> :ok))
    :ok
  end

  defp call(server, fun, args, opts) do
    with {:ok, job} <- async(server, fun, args, opts), do: await(job, opts[:timeout])
  end

  defp await_until(job, limit) do
    receive do
      {^job, result} -> result
    after
      remaining(limit) ->
        cancel(job)
        {:error, :timeout}
    end
  end

  defp expiry(limit) when limit in [nil, :infinity], do: :infinity
  defp expiry(ms), do: System.monotonic_time(:millisecond) + ms
  defp remaining(:infinity), do: :infinity
  defp remaining(limit), do: max(limit - System.monotonic_time(:millisecond), 0)

  # Callers read the native handle directly, so the GenServer is not a bottleneck.
  defp handle(server), do: :persistent_term.get({__MODULE__, server})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    online = System.schedulers_online()

    started =
      Native.new(
        Keyword.fetch!(opts, :trusted_setup),
        Keyword.get(opts, :precompute, 0),
        Keyword.get(opts, :express, online),
        Keyword.get(opts, :bulk, online),
        Keyword.get(opts, :bulk_nice, 10),
        Keyword.get(opts, :max_queue, 4096),
        Keyword.get(opts, :max_batch_cells, 256)
      )

    with {:ok, engine} <- started do
      key = {__MODULE__, Keyword.fetch!(opts, :name)}
      :persistent_term.put(key, engine)
      {:ok, {key, engine}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, {key, engine}) do
    Native.stop(engine)
    :persistent_term.erase(key)
  end
end
