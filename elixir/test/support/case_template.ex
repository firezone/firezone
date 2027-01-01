defmodule Portal.CaseTemplate do
  @moduledoc """
  Injects the SQL sandbox setup into our ExUnit case templates.

  This is a plain `__using__/1` macro rather than an `ExUnit.CaseTemplate` on
  purpose: nesting a case template inside another case template makes ExUnit
  emit a duplicate `__ex_unit__(:setup, ...)` clause, which the compiler flags
  as redundant.
  """

  @doc """
  Erlang compiler options for test modules.

  A test runs once, so optimizing its code costs more time than it saves.
  """
  def compile_options do
    [
      :no_copt,
      :no_bool_opt,
      :no_share_opt,
      :no_recv_opt,
      :no_bsm_opt,
      :no_ssa_opt,
      :no_throw_opt,
      :no_postopt
    ]
  end

  defmacro __using__(_opts) do
    quote do
      setup tags do
        # Tests use the sandbox pool; let child processes inherit it directly.
        Portal.Repo.put_dynamic_repo(Portal.Repo)
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(Portal.Repo)

        unless tags[:async] do
          Ecto.Adapters.SQL.Sandbox.mode(Portal.Repo, {:shared, self()})
        end

        :ok
      end
    end
  end
end
