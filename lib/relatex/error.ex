defmodule Relatex.Error do
  @moduledoc """
  A structured query, connection, or parameter error.

  Relate supplies the Neo4j status `code`, GQL status, failure stage, and
  `retryable` flag. Errors detected in the Elixir binding have the code
  `"Relatex.BindingError"`, stage `"binding"`, and a `nil` GQL status.

  `"Relatex.Overloaded"` (stage `"admission"`) means a finite owner reached its
  in-flight limit. The operation was refused before execution and is safe to
  retry. Its GQL status is `nil` and its retryable flag is true.

  `"Relatex.DecodeError"` (stage `"decode"`) means the statement succeeded but
  its result could not be represented in Elixir. Its retryable flag is false.
  An auto-commit write can already be durable. In an explicit batch the owner
  rolls back the transaction on a decode error.
  """

  @type t :: %__MODULE__{
          code: String.t(),
          gql_status: String.t() | nil,
          stage: String.t(),
          retryable: boolean(),
          message: String.t()
        }
  defexception [:code, :gql_status, :stage, :message, retryable: false]

  @doc false
  def from_native({:binding, message}),
    do: %__MODULE__{code: "Relatex.BindingError", stage: "binding", message: message}

  def from_native({:decode, message}),
    do: %__MODULE__{code: "Relatex.DecodeError", stage: "decode", message: message}

  def from_native(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok,
       %{
         "code" => code,
         "gql_status" => status,
         "stage" => stage,
         "retryable" => retryable,
         "message" => message
       }} ->
        %__MODULE__{
          code: code,
          gql_status: status,
          stage: stage,
          retryable: retryable,
          message: message
        }

      _ ->
        from_native({:binding, "Relate returned an invalid error envelope"})
    end
  end
end
