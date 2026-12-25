defmodule KZG.Engine.Native do
  @moduledoc false
  @on_load :on_load

  def on_load, do: :erlang.load_nif(:filename.join(:code.priv_dir(:ckzg), ~c"kzg_engine"), 0)

  def new(_path, _precompute, _express, _bulk, _bulk_nice, _max_queue, _max_batch_cells),
    do: :erlang.nif_error(:not_loaded)

  def submit(_engine, _op, _args, _lane, _timeout), do: :erlang.nif_error(:not_loaded)
  def cancel(_job), do: :erlang.nif_error(:not_loaded)
  def info(_engine), do: :erlang.nif_error(:not_loaded)
  def stop(_engine), do: :erlang.nif_error(:not_loaded)
end
