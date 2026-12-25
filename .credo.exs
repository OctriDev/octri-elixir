%{
  configs: [
    %{
      name: "default",
      files: %{included: ["lib/", "test/", "mix.exs"], excluded: [~r"/deps/", ~r"/_build/"]},
      strict: true
    }
  ]
}
