defmodule MuroPlug.StepInlineTest do
  # The emitter writes no `@compile {:inline, ...}`, and OTP leaves
  # local calls as calls unless that attribute lists them. The mix
  # compiler injects the list. This checks the beam that mix loaded.
  use ExUnit.Case, async: true

  test "the compiled step beam has no local calls to the inlined helpers" do
    path = :code.which(MuroPlug.Step)
    assert is_list(path)

    {:beam_file, MuroPlug.Step, _exports, _attrs, _compile, code} = :beam_disasm.file(path)

    entries =
      Map.new(code, fn {:function, name, arity, entry, _instrs} ->
        {{name, arity}, entry}
      end)

    targets = Mix.Tasks.Compile.MuroStep.inline()
    missing = Enum.reject(targets, &Map.has_key?(entries, &1))
    assert missing == []

    labels =
      targets
      |> Enum.map(&Map.fetch!(entries, &1))
      |> MapSet.new()

    calls =
      Enum.reduce(code, 0, fn {:function, _name, _arity, _entry, instrs}, count ->
        Enum.reduce(instrs, count, fn
          {:call, _, {:f, label}}, n ->
            if MapSet.member?(labels, label), do: n + 1, else: n

          {:call_only, _, {:f, label}}, n ->
            if MapSet.member?(labels, label), do: n + 1, else: n

          {:call_last, _, {:f, label}, _}, n ->
            if MapSet.member?(labels, label), do: n + 1, else: n

          _, n ->
            n
        end)
      end)

    assert calls == 0
  end
end
