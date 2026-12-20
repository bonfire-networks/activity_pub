defmodule ActivityPub.FunctionAdapter do
  @moduledoc """
  A Tesla adapter for tests that answers each request with the function given as its `:fun` option, eg. `Tesla.client(middleware, {ActivityPub.FunctionAdapter, fun: fn env -> {:ok, %{env | status: 200}} end})`.

  Tesla no longer takes a function as the adapter itself. For one canned response per URL across the whole test process, `Tesla.Mock` is simpler; this is for a client of its own, eg. to test one middleware or to count requests.
  """
  @behaviour Tesla.Adapter

  @impl Tesla.Adapter
  def call(env, opts), do: Keyword.fetch!(opts, :fun).(env)
end
