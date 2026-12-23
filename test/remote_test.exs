defmodule K6Ex.RemoteTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Analytics, Error, FakeS3, ReadError, Results, Summary}
  alias K6Ex.Bench.Dataset

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @vortex System.get_env("K6EX_SKIP_VORTEX") != "1"
  @storages if @vortex, do: [:json, :vortex], else: [:json]

  setup %{tmp_dir: root} do
    source = Path.join(root, "samples.ndjson")
    Dataset.write!(source, samples: 3_000)
    %{s3: FakeS3.start!(), source: source}
  end

  defp import!(source, root, storage \\ :json) do
    {:ok, run} =
      Results.import(source,
        storage: storage,
        results_dir: Path.join(root, "runs"),
        label: "release 7"
      )

    run
  end

  defp publish(run, s3, opts \\ []),
    do:
      Results.publish(
        run,
        Keyword.merge([destination: "s3://bucket/team a/perf/"] ++ s3.options, opts)
      )

  defp open(location, s3, root, opts \\ []),
    do: Results.open(location, [cache_dir: Path.join(root, "cache")] ++ opts ++ s3.options)

  defp p95(run) do
    run
    |> Analytics.metric("http_req_duration")
    |> Analytics.group_by("name")
    |> Analytics.aggregate([:count, :p95])
    |> Analytics.collect()
  end

  test "a published run reads like the local one", %{s3: s3, source: source, tmp_dir: root} do
    for storage <- @storages do
      run = import!(source, root, storage)
      # Files that are not named in the manifest, and private fields.
      File.write!(Path.join(run.path, "execution.log"), "secret log")

      assert {:ok, location} = publish(run, s3)
      assert location == "s3://bucket/team a/perf/runs/#{run.id}"

      samples = run.manifest["artifacts"]["samples"]
      prefix = "team a/perf/runs/#{run.id}/"

      assert for(key <- FakeS3.keys(s3), String.starts_with?(key, prefix), do: key) ==
               Enum.map(
                 ["analysis.json", "manifest.json", "metrics.json", samples],
                 &(prefix <> &1)
               )

      # The manifest is the last write.
      assert {"PUT", last, _} =
               s3 |> FakeS3.requests() |> Enum.filter(&(elem(&1, 0) == "PUT")) |> List.last()

      assert last == prefix <> "manifest.json"
      stored = FakeS3.objects(s3)[last].body
      assert JSON.decode!(stored)["label"] == "release 7"
      refute is_map_key(JSON.decode!(stored), "owner")

      assert {:ok, remote} = open(location, s3, root, download: storage == :json)
      assert remote.manifest["sample_count"] == 3_000
      {:ok, expected} = p95(run)
      {:ok, found} = p95(remote)
      assert found["rows"] == expected["rows"]
      assert Enum.to_list(Results.samples(remote)) == Enum.to_list(Results.samples(run))
      assert Summary.build(remote) == Summary.build(run)

      # Other ways to write the same location.
      assert {:ok, _} = open("s3://bucket/team a/perf/#{run.id}/", s3, root)

      for text <- [stored, inspect(remote), inspect(remote.remote.source)],
          do: refute(text =~ FakeS3.secret())

      assert :ok = Results.forget(remote)
      refute File.exists?(remote.path)
      assert File.exists?(run.path)
      assert {:error, %Error{kind: :invalid_options}} = Results.forget(run)
      assert {:ok, _} = open(location, s3, root)
    end
  end

  test "values that setup returned are not published", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    path = Path.join(run.path, "summary.json")
    # As k6ex 0.2.0 kept it.
    old = ~s({"metrics":{"http_reqs":{"rate":2.5}},"setup_data":{"token":"setup-secret"}})
    File.write!(path, old)
    artifacts = Map.put(run.manifest["artifacts"], "summary", "summary.json")
    {:ok, run} = K6Ex.Manifest.update(run, %{"artifacts" => artifacts})

    assert {:ok, location} = publish(run, s3)
    assert {:ok, ^location} = publish(run, s3)
    for {_, object} <- FakeS3.objects(s3), do: refute(object.body =~ "setup-secret")
    assert File.read!(path) == old

    assert {:ok, remote} = open(location, s3, root)

    assert remote.path |> Path.join("summary.json") |> File.read!() |> JSON.decode!() ==
             %{"metrics" => %{"http_reqs" => %{"rate" => 2.5}}}

    # What cannot be checked is not sent.
    File.write!(path, ~s({"setup_data":{"token":"setup-secret"))
    other = [destination: "s3://bucket/other"]
    assert {:error, %Error{kind: :invalid_output, message: message}} = publish(run, s3, other)
    assert message =~ "exclude"
    refute Enum.any?(FakeS3.keys(s3), &String.starts_with?(&1, "other/"))
    assert {:ok, _} = publish(run, s3, [exclude: ["summary"]] ++ other)
  end

  test "samples are never downloaded unasked", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    {:ok, location} = publish(run, s3)
    FakeS3.requests(s3)

    assert {:ok, remote} = open(location, s3, root)
    refute Enum.any?(FakeS3.requests(s3), fn {_, key, _} -> key =~ "samples" end)
    assert {:ok, %{"requests" => _}} = Summary.build(remote)
    assert {:ok, %{"http_reqs" => _}} = Results.metrics(remote)

    error = assert_raise ReadError, fn -> Enum.to_list(Results.samples(remote)) end
    assert Exception.message(error) =~ "download: true"
    assert {:error, %Error{message: message}} = p95(remote)
    assert message =~ "download: true"

    # A complete copy is used again, a damaged one is not.
    assert {:ok, copy} = open(location, s3, root, download: true)
    FakeS3.requests(s3)
    assert {:ok, again} = open(location, s3, root)
    assert {:ok, _} = p95(again)
    refute Enum.any?(FakeS3.requests(s3), fn {_, key, _} -> key =~ "samples" end)
    File.write!(Path.join(copy.path, "metrics.json"), "{}")
    assert {:ok, fixed} = open(location, s3, root)
    assert {:ok, %{"http_reqs" => _}} = Results.metrics(fixed)
    # The copy is a complete run by itself.
    assert {:ok, _} = Results.open(copy.path)
  end

  if @vortex do
    test "Vortex samples are read in parts", %{s3: s3, tmp_dir: root} do
      big = Path.join(root, "big.ndjson")
      Dataset.write!(big, samples: 200_000)
      run = import!(big, root, :vortex)
      {:ok, location} = publish(run, s3)
      size = File.stat!(Path.join(run.path, "samples.vortex")).size
      {:ok, remote} = open(location, s3, root)
      refute File.exists?(Path.join(remote.path, "samples.vortex"))
      FakeS3.requests(s3)

      from = run.manifest["min_timestamp_ns"]

      query = fn run ->
        run
        |> Analytics.metric("http_req_duration")
        |> Analytics.between(from, from + 5_000_000_000)
        |> Analytics.aggregate(:count)
        |> Analytics.collect()
      end

      {:ok, expected} = query.(run)
      assert {:ok, %{"rows" => rows}} = query.(remote)
      assert rows == expected["rows"]
      read = for {"GET", _, bytes} <- FakeS3.requests(s3), reduce: 0, do: (sum -> sum + bytes)
      assert read > 0 and read < size / 4, "read #{read} of #{size} bytes"

      # A file that was replaced is noticed.
      key = "team a/perf/runs/#{run.id}/samples.vortex"
      object = FakeS3.objects(s3)[key]
      FakeS3.put(s3, key, %{object | body: object.body <> "x"})
      assert {:error, %Error{kind: :invalid_output, message: message}} = open(location, s3, root)
      assert message =~ "does not match"
      FakeS3.delete(s3, key)
      assert {:error, %Error{kind: :invalid_output}} = open(location, s3, root)
    end
  end

  test "an interrupted upload is no run, and publishing again completes it",
       %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    location = "s3://bucket/team a/perf/runs/#{run.id}"
    test = self()

    # Every step can be the last one. 403 is not repeated.
    for stopped <- ["samples.ndjson.gz", "metrics.json", "analysis.json", "manifest.json"] do
      FakeS3.fault(s3, fn method, key ->
        if method == "PUT" and String.ends_with?(key, stopped), do: 403
      end)

      assert {:error, %Error{kind: :remote_failure, run: ^run, message: message}} =
               publish(run, s3)

      assert message =~ "InternalError"
      refute message =~ "test-key"
      expected = if stopped == "samples.ndjson.gz", do: :not_found, else: :incomplete_publication
      assert {:error, %Error{kind: ^expected}} = open(location, s3, root)
    end

    assert {:ok, [%{"problem" => "incomplete_publication", "id" => id}]} =
             Results.list("s3://bucket/team a/perf", s3.options)

    assert id == run.id

    # The next attempt uploads only what is missing.
    FakeS3.fault(s3, fn _, _ -> nil end)
    FakeS3.requests(s3)
    assert {:ok, ^location} = publish(run, s3)
    assert [{"PUT", manifest, _}] = Enum.filter(FakeS3.requests(s3), &(elem(&1, 0) == "PUT"))
    assert manifest =~ "manifest.json"
    assert {:ok, ^location} = publish(run, s3)
    refute Enum.any?(FakeS3.requests(s3), &(elem(&1, 0) == "PUT"))
    send(test, :done)
    assert_received :done
    assert {:ok, _} = Results.open(run.path)
  end

  test "short outages and lost responses are repeated", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    {:ok, counts} = Agent.start_link(fn -> %{} end)

    # Each request first fails, and then loses its answer after it took effect.
    FakeS3.fault(s3, fn method, key ->
      n =
        Agent.get_and_update(
          counts,
          &{&1[{method, key}] || 0, Map.update(&1, {method, key}, 1, fn n -> n + 1 end)}
        )

      if method == "PUT", do: Enum.at([503, :lose_response], n)
    end)

    assert {:ok, location} = publish(run, s3)
    FakeS3.fault(s3, fn _, _ -> nil end)
    assert {:ok, _} = open(location, s3, root, download: true)
  end

  test "nothing is replaced", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    {:ok, location} = publish(run, s3)
    before = FakeS3.objects(s3)

    File.write!(Path.join(run.path, "analysis.json"), "{}")
    assert {:error, %Error{kind: :remote_conflict, message: message}} = publish(run, s3)
    assert message =~ "Nothing was replaced"
    assert {:error, %Error{kind: :remote_conflict}} = publish(run, s3, exclude: [:analysis])

    # Without a manifest too, when an older upload left another file.
    FakeS3.delete(s3, String.replace_prefix(location, "s3://bucket/", "") <> "/manifest.json")
    assert {:error, %Error{kind: :remote_conflict}} = publish(run, s3)
    assert map_size(FakeS3.objects(s3)) == map_size(before) - 1

    assert {:ok, _} =
             publish(run, s3, destination: "s3://bucket/elsewhere", exclude: ["analysis"])
  end

  test "damaged publications are refused", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    {:ok, location} = publish(run, s3)
    prefix = "team a/perf/runs/#{run.id}/"
    manifest = FakeS3.objects(s3)[prefix <> "manifest.json"]
    decoded = JSON.decode!(manifest.body)
    replace = &FakeS3.put(s3, prefix <> "manifest.json", %{manifest | body: &1})

    file = decoded["publication"]["files"]["metrics"]
    outside = %{file | "file" => "../../escape"}

    for bad <- [
          "not json",
          "[]",
          JSON.encode!(Map.delete(decoded, "publication")),
          JSON.encode!(%{decoded | "id" => "other"}),
          JSON.encode!(put_in(decoded["publication"]["files"]["log"], file)),
          JSON.encode!(
            decoded
            |> put_in(["publication", "files", "metrics"], outside)
            |> put_in(["artifacts", "metrics"], "../../escape")
          ),
          String.duplicate(" ", 1_048_577)
        ] do
      replace.(bad)
      assert {:error, %Error{kind: :invalid_output}} = open(location, s3, root)
    end

    replace.(JSON.encode!(%{decoded | "schema_version" => 9}))
    assert {:error, %Error{kind: :incompatible_schema}} = open(location, s3, root)

    replace.(manifest.body)
    metrics = FakeS3.objects(s3)[prefix <> "metrics.json"]
    FakeS3.put(s3, prefix <> "metrics.json", %{metrics | body: "{}"})
    assert {:error, %Error{kind: :invalid_output, message: message}} = open(location, s3, root)
    assert message =~ "does not match"
    FakeS3.delete(s3, prefix <> "metrics.json")
    assert {:error, %Error{kind: :invalid_output}} = open(location, s3, root)
    assert Path.wildcard(Path.join(root, "**/*.partial")) == []
    refute File.exists?(Path.join(root, "escape"))
  end

  test "lists local and remote runs alike", %{s3: s3, source: source, tmp_dir: root} do
    # More than one page of the fake server.
    runs = for _ <- 1..5, do: import!(source, root)
    for run <- runs, do: {:ok, _} = publish(run, s3)
    FakeS3.put(s3, "team a/perf/runs/broken/manifest.json", %{body: "{", sha256: nil})
    File.mkdir_p!(Path.join(root, "runs/broken"))

    {:ok, local} = Results.list(Path.join(root, "runs"))
    {:ok, remote} = Results.list("s3://bucket/team a/perf/", s3.options)

    assert Enum.map(local, &Map.delete(&1, "location")) ==
             Enum.map(remote, &Map.delete(&1, "location"))

    assert Enum.map(local, & &1["id"]) == Enum.reverse(Enum.map(runs, & &1.id)) ++ ["broken"]
    assert %{"label" => "release 7", "sample_count" => 3_000, "problem" => nil} = hd(remote)
    assert List.last(remote)["problem"] == "invalid_output"
    assert {:ok, _} = Results.open(hd(local)["location"])
    assert {:ok, _} = open(hd(remote)["location"], s3, root)

    assert {:ok, []} = Results.list(Path.join(root, "nothing"))
    assert {:ok, []} = Results.list("s3://bucket/nothing", s3.options)

    assert {:error, %Error{kind: :invalid_options, message: message}} =
             Results.list("s3://bucket/team a/perf", [max_runs: 3] ++ s3.options)

    assert message =~ "max_runs"
    FakeS3.fault(s3, fn _, key -> if key =~ "broken", do: 403 end)

    assert {:error, %Error{kind: :remote_failure}} =
             Results.list("s3://bucket/team a/perf", s3.options)
  end

  test "mistakes are found before any request", %{s3: s3, source: source, tmp_dir: root} do
    run = import!(source, root)
    unfinished = %{run | manifest: %{run.manifest | "data_state" => "partial"}}

    for {run, opts} <- [
          {unfinished, []},
          {run, [destination: nil]},
          {run, [destination: "/tmp/x"]},
          {run, [destination: "s3://B/x"]},
          {run, [destination: "s3://bucket/../x"]},
          {run, [exclude: ["samples"]]},
          {run, [secret_key: "a"]},
          {run, [endpoint: "http://example.com"]},
          {run, [endpoint: "ftp://example.com"]},
          {run, [credentials: {"only"}]},
          {run, [timeout: 0]}
        ] do
      options = Keyword.merge([destination: "s3://bucket"] ++ s3.options, opts)
      assert {:error, %Error{kind: :invalid_options}} = Results.publish(run, options)
    end

    for bad <- ["s3://bucket", "s3://bucket/a/b c", "gs://bucket/a"],
        do: assert({:error, %Error{kind: :invalid_options}} = Results.open(bad, s3.options))

    assert {:error, %Error{kind: :invalid_options}} = Results.open(run.path, download: true)
    assert FakeS3.requests(s3) == []

    assert {:error, %Error{kind: :remote_failure, message: message}} =
             publish(run, s3, [])
             |> then(fn {:ok, l} ->
               Results.open(l, Keyword.put(s3.options, :credentials, {"wrong", "x"}))
             end)

    assert message =~ "AccessDenied"
  end

  # Against a real server, only when asked. The bucket must exist, and the runs stay in it:
  #   K6EX_S3_TEST=s3://bucket/prefix AWS_ENDPOINT_URL=... AWS_ACCESS_KEY_ID=... mix test --only live_s3
  @tag :live_s3
  test "works with a real server", %{source: source, tmp_dir: root} do
    destination = System.fetch_env!("K6EX_S3_TEST")

    for storage <- @storages do
      run = import!(source, root, storage)
      assert {:ok, location} = Results.publish(run, destination: destination)
      assert {:ok, ^location} = Results.publish(run, destination: destination)
      File.write!(Path.join(run.path, "analysis.json"), "{}")

      assert {:error, %Error{kind: :remote_conflict}} =
               Results.publish(run, destination: destination)

      {:ok, remote} =
        Results.open(location, cache_dir: Path.join(root, "live"), download: storage == :json)

      {:ok, expected} = p95(run)
      {:ok, found} = p95(remote)
      assert found["rows"] == expected["rows"]
      {:ok, runs} = Results.list(destination)
      assert Enum.any?(runs, &(&1["location"] == location and &1["problem"] == nil))
      assert {:error, %Error{kind: :not_found}} = Results.open(destination <> "/missing")
    end
  end
end
