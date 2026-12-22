Logger.configure(level: :warning)
Application.put_env(:phoenix, :json_library, JSON)

excluded =
  if(System.get_env("K6EX_REAL_K6") == "1", do: [], else: [:real_k6]) ++
    if(System.get_env("K6EX_S3_TEST"), do: [], else: [:live_s3])

ExUnit.start(exclude: excluded)
