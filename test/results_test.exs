defmodule K6Ex.ResultsTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Error, Manifest, ReadError, Results}

  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "k6ex-results-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "imports and reopens actual samples without k6", %{root: root} do
    assert {:ok, run} = K6Ex.Results.import(@fixture, label: "baseline", results_dir: root)
    assert {:ok, reopened} = Results.open(run.path)
    assert reopened == run
    assert reopened.manifest["engine_status"] == "unknown"
    assert reopened.manifest["threshold_verdict"] == "unknown"
    assert reopened.manifest["data_state"] == "complete"
    assert reopened.manifest["sample_count"] == 15
    assert {:ok, definitions} = Results.metrics(reopened)
    assert definitions["custom_latency"]["type"] == "trend"
    assert definitions["custom_latency"]["contains"] == "time"

    assert [sample] =
             Enum.to_list(
               Results.samples(reopened,
                 metric: "http_req_duration",
                 tags: %{"name" => "fixture"}
               )
             )

    assert [%{value: sample.value}] ==
             Enum.to_list(Results.samples(reopened, metric: sample.metric, fields: [:value]))

    assert is_integer(sample.timestamp_ns)

    assert Enum.empty?(
             Results.samples(reopened, metric: sample.metric, until_ns: sample.timestamp_ns)
           )

    assert [^sample] =
             Enum.to_list(
               Results.samples(reopened, metric: sample.metric, from_ns: sample.timestamp_ns)
             )

    assert {:ok, 1} = Results.reduce_samples(reopened, [], 0, fn _point, n -> {:halt, n + 1} end)

    assert File.read!(@fixture) ==
             run.path |> Path.join("samples.ndjson.gz") |> File.read!() |> :zlib.gunzip()

    assert File.stat!(run.path).mode |> Bitwise.band(0o777) == 0o700
  end

  test "malformed output includes a recoverable path and precise read error", %{root: root} do
    source = Path.join(root, "bad.ndjson")
    contents = File.read!(@fixture) <> "{"
    File.write!(source, contents)

    assert {:error, %Error{kind: :invalid_output, run: run, causes: [%ReadError{line: 31}]}} =
             K6Ex.Results.import(source, results_dir: root)

    assert {:ok, ^run} = Results.open(run.path)
    assert run.manifest["data_state"] == "partial"
    assert run.manifest["artifacts"] == %{"raw" => "raw.ndjson"}
    assert File.read!(Path.join(run.path, "raw.ndjson")) == contents
    assert File.read!(source) == contents

    assert {:ok, salvaged} = K6Ex.Results.import(source, results_dir: root, mode: :salvage)
    assert salvaged.manifest["skipped_records"] == 1
    assert salvaged.manifest["data_state"] == "partial"
    assert Enum.count(Results.samples(salvaged)) == 15
  end

  test "imports a gzip file as recorded by k6", %{root: root} do
    source = Path.join(root, "samples.json.gz")
    File.mkdir_p!(root)
    File.write!(source, @fixture |> File.read!() |> :zlib.gzip())
    {:ok, plain} = K6Ex.Results.import(@fixture, results_dir: root)
    {:ok, run} = K6Ex.Results.import(source, results_dir: root)

    assert Enum.to_list(Results.samples(run)) == Enum.to_list(Results.samples(plain))

    assert run.path |> Path.join("samples.ndjson.gz") |> File.read!() |> :zlib.gunzip() ==
             File.read!(@fixture)
  end

  test "imports every member of joined gzip files", %{root: root} do
    File.mkdir_p!(root)
    source = Path.join(root, "joined.json.gz")
    {first, last} = @fixture |> File.read!() |> String.split_at(1_000)
    joined = :zlib.gzip(first) <> :zlib.gzip(last)
    {:ok, plain} = K6Ex.Results.import(@fixture, results_dir: root)

    File.write!(source, joined)
    assert {:ok, run} = K6Ex.Results.import(source, results_dir: root)
    assert run.manifest["sample_count"] == plain.manifest["sample_count"]
    assert Enum.to_list(Results.samples(run)) == Enum.to_list(Results.samples(plain))

    # Whatever cannot be read is an error, not a shorter run.
    for bad <- [joined <> "not gzip", binary_part(joined, 0, byte_size(joined) - 9)] do
      File.write!(source, bad)
      assert {:error, %K6Ex.Error{}} = K6Ex.Results.import(source, results_dir: root)
    end
  end

  test "raises and returns tagged errors for late corruption", %{root: root} do
    assert {:ok, run} = K6Ex.Results.import(@fixture, results_dir: root)
    stored = Path.join(run.path, "samples.ndjson.gz")
    plain = stored |> File.read!() |> :zlib.gunzip()
    File.write!(stored, :zlib.gzip(plain <> "{"))
    assert {:ok, reopened} = Results.open(run.path)
    assert [%K6Ex.Sample{}] = reopened |> Results.samples() |> Enum.take(1)
    assert_raise ReadError, fn -> Enum.count(Results.samples(reopened)) end

    assert {:error, %ReadError{line: 31}} =
             Results.reduce_samples(reopened, [], 0, fn _, n -> {:cont, n + 1} end)

    # A cut off file must not look like a shorter run.
    whole = :zlib.gzip(plain)

    for size <- [byte_size(whole) - 9, div(byte_size(whole), 2)] do
      File.write!(stored, binary_part(whole, 0, size))
      assert_raise ReadError, fn -> Enum.count(Results.samples(reopened)) end
    end
  end

  @tag :linux
  test "settles unfinished runs only when their writer is provably gone", %{root: root} do
    {:ok, run} = Manifest.create(root, %{"engine_status" => "running"})
    owner = run.manifest["owner"]

    status = fn attrs ->
      {:ok, _} = Manifest.update(run, attrs)
      {:ok, opened} = Results.open(run.path)
      {opened.manifest["engine_status"], opened.manifest["data_state"]}
    end

    assert {"running", "pending"} = status.(%{})
    # A reused PID and a reboot both prove the writer is gone.
    dead = %{owner | "os_started" => "1"}
    assert {"interrupted", "absent"} = status.(%{"owner" => dead})
    assert {"interrupted", "absent"} = status.(%{"owner" => %{owner | "boot_id" => "earlier"}})

    for unknown <- [nil, "bad", %{dead | "host" => "other"}, %{dead | "pid_namespace" => "other"}] do
      assert {"running", "pending"} = status.(%{"owner" => unknown})
    end

    # Died between moving the samples and recording them.
    File.write!(Path.join(run.path, "samples.ndjson.gz"), "")

    attrs = %{
      "owner" => dead,
      "engine_status" => "succeeded",
      "artifacts" => %{"raw" => "raw.ndjson"}
    }

    assert {"succeeded", "partial"} = status.(attrs)
    {:ok, opened} = Results.open(run.path)
    assert opened.manifest["artifacts"] == %{"raw" => "samples.ndjson.gz"}
  end

  test "rejects absolute paths, traversal, symlinks and unknown manifest versions", %{root: root} do
    assert {:ok, run} = K6Ex.Results.import(@fixture, results_dir: root)
    original = run.manifest
    manifest_path = Path.join(run.path, "manifest.json")
    File.ln_s!(@fixture, Path.join(run.path, "redirect.ndjson"))

    for unsafe <- [@fixture, "../samples.ndjson", "redirect.ndjson", "parts/../samples.ndjson"] do
      manifest = put_in(original, ["artifacts", "samples"], unsafe)
      assert :ok = Manifest.write_json(manifest_path, manifest)
      assert {:error, %Error{kind: :invalid_output}} = Results.open(run.path)
    end

    assert :ok = Manifest.write_json(manifest_path, Map.put(original, "schema_version", 2))
    assert {:error, %Error{kind: :incompatible_schema}} = Results.open(run.path)
  end
end
