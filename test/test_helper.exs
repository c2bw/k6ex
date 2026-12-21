Logger.configure(level: :warning)
Application.put_env(:phoenix, :json_library, JSON)
ExUnit.start(exclude: if(System.get_env("K6EX_REAL_K6") == "1", do: [], else: [:real_k6]))
