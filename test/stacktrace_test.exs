defmodule Octri.StacktraceTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver
  alias Octri.Stacktrace

  setup do
    %{receiver: Receiver.start()}
  end

  defp explode(value) do
    raise ArgumentError, "boom #{value}"
  end

  defp frames(receiver),
    do: receiver |> Receiver.payloads() |> List.last() |> get_in(["error", "frames"])

  test "the top frame is the raise site with its source", %{receiver: receiver} do
    try do
      explode(1)
    rescue
      error -> Octri.capture_error(error, stacktrace: __STACKTRACE__)
    end

    assert [top, test | _rest] = frames(receiver)
    assert top["function"] == "Octri.StacktraceTest.explode/1"
    assert top["filename"] == "test/stacktrace_test.exs"
    assert top["inApp"]
    assert top["contextLine"] =~ "raise ArgumentError"
    assert top["lineno"] in 1..30
    assert length(top["preContext"]) == 5
    assert length(top["postContext"]) == 5
    assert test["function"] =~ "Octri.StacktraceTest.\"test the top frame"
  end

  test "library frames name their application and carry no source", %{receiver: receiver} do
    try do
      Enum.map([1], fn _ -> Plug.Conn.put_status(%Plug.Conn{}, :nonsense) end)
    rescue
      error -> Octri.capture_error(error, stacktrace: __STACKTRACE__)
    end

    frames = frames(receiver)
    plug = Enum.find(frames, &(&1["function"] =~ "Plug.Conn"))
    assert plug["filename"] =~ ~r"^plug/lib/plug/conn"
    refute plug["inApp"]
    assert Enum.any?(frames, &(&1["filename"] == "elixir/lib/enum.ex" and not &1["inApp"]))

    refute Enum.any?(frames, &(not &1["inApp"] and Map.has_key?(&1, "contextLine")))
  end

  test "a failure without a stacktrace shows where it was reported", %{receiver: receiver} do
    Octri.capture_error(:made_up)
    assert [%{"function" => function} | _] = frames(receiver)
    assert function =~ "a failure without a stacktrace"
  end

  test "built-in functions and anonymous functions have frames" do
    assert [
             %{
               "function" => ":erlang.binary_to_integer/1",
               "filename" => "erts",
               "inApp" => false
             },
             %{"filename" => "nofile", "inApp" => true},
             %{"function" => "anonymous fn/1 in Octri.StacktraceTest.explode/1"}
           ] =
             Stacktrace.frames([
               {:erlang, :binary_to_integer, ["x"], [error_info: %{}]},
               {fn -> :ok end, [], []},
               {__MODULE__, :"-explode/1-fun-0-", ["hunter2"], []},
               :nonsense
             ])
  end

  test "Erlang dependencies, compiled with an absolute path, are named the same way", %{
    receiver: receiver
  } do
    try do
      :telemetry.span([:x], %{}, fn -> raise "x" end)
    rescue
      error -> Octri.capture_error(error, stacktrace: __STACKTRACE__)
    end

    assert Enum.any?(
             frames(receiver),
             &(&1["filename"] == "telemetry/src/telemetry.erl" and not &1["inApp"])
           )
  end

  test "library code a macro put into your module is not yours" do
    location = [file: ~c"/build/shop/deps/plug/lib/plug/router.ex", line: 259]

    assert [%{"filename" => "plug/lib/plug/router.ex", "inApp" => false, "lineno" => 259}] =
             Stacktrace.frames([{__MODULE__, :dispatch, 2, location}])
  end

  test "recursion is cut to the innermost frames" do
    entries = List.duplicate({Octri.StacktraceTest, :explode, 1, [file: ~c"a.ex", line: 1]}, 200)
    assert length(Stacktrace.frames(entries)) == 64
  end

  # A module compiled where a project keeps it, loaded as part of an application.
  defp load(app, source, module) do
    on_exit(fn ->
      Application.unload(app)
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end)

    Code.put_compiler_option(:relative_paths, true)

    [{^module, beam}] =
      Code.compile_string("defmodule #{inspect(module)}, do: def(run, do: :ok)", source)

    {:ok, {^module, [compile_info: info]}} = :beam_lib.chunks(beam, [:compile_info])
    assert to_string(info[:source]) == source

    :ok =
      :application.load(
        {:application, app, modules: [module], applications: [:kernel], vsn: ~c"1"}
      )

    module
  end

  defp in_app(module, file \\ "lib/x.ex") do
    [frame] = Stacktrace.frames([{module, :run, 0, [file: String.to_charlist(file), line: 1]}])
    {frame["filename"], frame["inApp"]}
  end

  test "dependencies are told from your code by where they were compiled" do
    assert in_app(load(:shop, "/build/shop/lib/x.ex", Shop)) == {"lib/x.ex", true}

    assert in_app(Shop, "/build/shop/src/x.erl") == {"/build/shop/src/x.erl", true}
    assert in_app(Shop, Path.expand("src/x.erl")) == {"src/x.erl", true}

    assert in_app(load(:decoy, "/build/shop/deps/decoy/lib/x.ex", Decoy)) ==
             {"decoy/lib/x.ex", false}
  end

  test "umbrella files are named from the root of the project" do
    assert in_app(load(:shop_web, "/build/apps/shop_web/lib/x.ex", ShopWeb)) ==
             {"apps/shop_web/lib/x.ex", true}
  end

  test "the in_app option decides when it is set" do
    module = load(:shop, "/build/shop/lib/x.ex", Shop)
    vendored = load(:decoy, "/build/shop/deps/decoy/lib/x.ex", Decoy)
    Receiver.start(in_app: [:decoy])
    assert {_file, false} = in_app(module)
    assert {_file, true} = in_app(vendored)
  end
end
