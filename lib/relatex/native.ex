defmodule Relatex.Native do
  @moduledoc false

  @on_load :load

  def load do
    path = :filename.join(:code.priv_dir(:relatex), ~c"relatex_nif")
    :erlang.load_nif(path, 0)
  end

  def open(_uri, _timeout), do: :erlang.nif_error(:nif_not_loaded)
  def query(_handle, _cypher, _params), do: :erlang.nif_error(:nif_not_loaded)
  def begin_tx(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def commit_tx(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def rollback_tx(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def close(_handle), do: :erlang.nif_error(:nif_not_loaded)
end
