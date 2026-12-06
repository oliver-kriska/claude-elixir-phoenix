defmodule DispatchFixture do
  def calls(command, module, function, args) do
    # ok: elixir-dynamic-system-cmd
    System.cmd("echo", args)
    # ruleid: elixir-dynamic-system-cmd
    System.cmd(command, args)

    # ok: elixir-erlang-apply-dynamic
    :erlang.apply(String, :trim, args)
    # ok: elixir-erlang-apply-dynamic
    :erlang.apply(:string, :trim, args)
    # ruleid: elixir-erlang-apply-dynamic
    :erlang.apply(module, :trim, args)
    # ruleid: elixir-erlang-apply-dynamic
    :erlang.apply(String, function, args)
  end
end
