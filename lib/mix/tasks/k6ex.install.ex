defmodule Mix.Tasks.K6ex.Install do
  @shortdoc "Installs k6 for this project"
  @moduledoc """
  Downloads a k6 release from GitHub into `.k6ex/bin`, where k6ex looks first.

      mix k6ex.install
      mix k6ex.install --version 1.6.1

  The archive must match its SHA-256 checksum. For the default version the
  checksum is part of k6ex. For another version it comes from the same release,
  which protects against a damaged download but not a tampered release.

  An installed copy of the same version is kept, unless you pass `--force`. k6ex
  never downloads anything while running a test.
  """
  use Mix.Task

  alias K6Ex.{CLI, Runner}

  @usage "Usage: mix k6ex.install [--version VERSION] [--force]"
  @default "2.4.0"
  @releases "https://github.com/grafana/k6/releases/download"
  @checksums %{
    "linux-amd64.tar.gz" => "5a5ecf23529ccf93135bc7e5b0c1cd5126ecf5f2672e22eed1556a0ab74abb87",
    "linux-arm64.tar.gz" => "7bb415f59d81ad649a86f6da6b3e1bd2e4e64e84909deef13e9bca70608abccb",
    "macos-amd64.zip" => "e4ab42bf4546fb13d54008dee1d018a37ff74f74536da27496c12cc1dfedfd59",
    "macos-arm64.zip" => "5715745adf4e5ebc92965b26b7785e54e685a370466448cb587b383330a24f20"
  }

  @compile {:no_warn_undefined, [:httpc, :public_key]}

  @impl Mix.Task
  def run(args) do
    opts =
      case CLI.parse!(args, [version: :string, force: :boolean], @usage) do
        {opts, []} -> opts
        _ -> Mix.raise(@usage)
      end

    version = opts |> Keyword.get(:version, @default) |> String.trim_leading("v")

    unless Regex.match?(~r/\A\d+\.\d+\.\d+\z/, version),
      do: Mix.raise("Expected a version such as #{@default}")

    target = Runner.installed_path()

    case !opts[:force] && File.exists?(target) && Runner.probe(target) do
      {:ok, _, ^version} ->
        Mix.shell().info("k6 #{version} is already installed at #{target}")

      _ ->
        install(version, target)
    end
  end

  defp install(version, target) do
    platform = platform()
    name = "k6-v#{version}-#{platform}"
    Mix.shell().info("Downloading #{name}")
    start_client()

    checksum =
      if version == @default, do: @checksums[platform], else: release_checksum(version, name)

    archive = fetch!("#{@releases}/v#{version}/#{name}")

    if :sha256 |> :crypto.hash(archive) |> Base.encode16(case: :lower) != checksum,
      do: Mix.raise("The checksum of #{name} does not match, nothing was installed")

    binary = extract!(archive, name)
    staged = target <> ".new"
    File.mkdir_p!(Path.dirname(target))
    File.write!(staged, binary)
    File.chmod!(staged, 0o755)

    case Runner.probe(staged) do
      {:ok, _, ^version} ->
        File.rename!(staged, target)
        Mix.shell().info("Installed k6 #{version} at #{target}")

      _ ->
        File.rm(staged)
        Mix.raise("The downloaded k6 does not run on this machine")
    end
  end

  defp platform do
    arch = :system_architecture |> :erlang.system_info() |> List.to_string()

    cpu =
      cond do
        String.starts_with?(arch, ["x86_64", "amd64"]) -> "amd64"
        String.starts_with?(arch, ["aarch64", "arm64"]) -> "arm64"
        true -> nil
      end

    case {:os.type(), cpu} do
      {{:unix, :linux}, cpu} when is_binary(cpu) -> "linux-#{cpu}.tar.gz"
      {{:unix, :darwin}, cpu} when is_binary(cpu) -> "macos-#{cpu}.zip"
      _ -> Mix.raise("There is no k6 download for this platform. Install it yourself, see k6.io")
    end
  end

  defp start_client do
    Mix.ensure_application!(:inets)
    Mix.ensure_application!(:ssl)
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])
  end

  defp release_checksum(version, name) do
    list = fetch!("#{@releases}/v#{version}/k6-v#{version}-checksums.txt")

    Enum.find_value(String.split(list, "\n"), fn line ->
      case String.split(line) do
        [checksum, ^name] -> checksum
        _ -> nil
      end
    end) || Mix.raise("The release has no checksum for #{name}")
  end

  defp fetch!(url) do
    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    options = [ssl: ssl, timeout: 300_000, connect_timeout: 15_000, autoredirect: true]
    request = {String.to_charlist(url), [{~c"user-agent", ~c"k6ex"}]}

    case :httpc.request(:get, request, options, body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> body
      {:ok, {{_, status, _}, _, _}} -> Mix.raise("Download failed with status #{status}: #{url}")
      {:error, reason} -> Mix.raise("Download failed: #{inspect(reason)}")
    end
  end

  # Reads only the binary, so no other archive path reaches the disk.
  defp extract!(archive, name) do
    root = String.replace(name, ~r/\.(tar\.gz|zip)\z/, "")
    entry = String.to_charlist(root <> "/k6")

    result =
      if String.ends_with?(name, ".zip"),
        do: :zip.extract(archive, [:memory, file_list: [entry]]),
        else: :erl_tar.extract({:binary, archive}, [:memory, :compressed, files: [entry]])

    case result do
      {:ok, [{_, binary}]} -> binary
      _ -> Mix.raise("The archive does not contain k6")
    end
  end
end
