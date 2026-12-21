# Public, documented Elixir functions must have typespecs. Macros have AST signatures.
missing =
  for module <- Application.spec(:k6ex, :modules),
      String.starts_with?(Atom.to_string(module), "Elixir.K6Ex"),
      {:docs_v1, _, _, _, doc, _, entries} = Code.fetch_docs(module),
      doc != :hidden,
      {{:function, name, arity}, _, _, docs, _} <- entries,
      docs != :hidden,
      {:ok, specs} = Code.Typespec.fetch_specs(module),
      docs == :none or not List.keymember?(specs, {name, arity}, 0),
      do: {module, name, arity}

if missing != [], do: Mix.raise("Missing docs or typespecs for #{inspect(missing)}")
