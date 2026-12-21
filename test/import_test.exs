defmodule K6Ex.ImportTest do
  use ExUnit.Case, async: true

  alias K6Ex.{Import, Metric, ReadError, Sample}
  alias K6Ex.Storage.JSON, as: JSONStorage

  defmodule FaultAdapter do
    @behaviour K6Ex.Storage

    @impl true
    def open_writer(_dir, _schema, opts) do
      {:ok, {self(), Keyword.fetch!(opts, :fault), 0}}
    end

    @impl true
    def append({owner, fault, index}, batch) do
      send(owner, {:append, index, Enum.map(batch, & &1.seq)})

      case {fault, index} do
        {:append, 1} -> {:error, :enospc}
        {:raise, 1} -> raise "close state belongs to importer"
        _ -> {:ok, {owner, fault, index + 1}}
      end
    end

    @impl true
    def finish({owner, fault, index}) do
      send(owner, {:finish, index})
      if fault == :finish, do: {:error, :eio}, else: {:ok, ["samples.part"]}
    end

    @impl true
    def abort({owner, _fault, index}) do
      send(owner, {:abort, index})
      :ok
    end

    @impl true
    def stream_batches(_artifacts, _opts), do: []
  end

  @tag :tmp_dir
  test "handles duplicate and out-of-order points independently of chunk size", %{tmp_dir: dir} do
    before_epoch = point("1969-12-31T23:59:59.999999999Z", "metric", %{"tags" => nil})

    after_epoch =
      point("1970-01-01T04:30:00.123456789+04:30", "metric", %{
        "tags" => %{"ステータス" => "200", "name" => ""},
        "future" => [1, nil]
      })

    definition = metric("metric", %{"future" => true})

    path =
      fixture(dir, [after_epoch, definition, before_epoch, definition, before_epoch], "\r\n")

    assert {:ok, report} = Import.validate(path, chunk_bytes: 3)
    assert report.count == 3
    assert report.min_timestamp_ns == -1
    assert report.max_timestamp_ns == 123_456_789
    assert report.unresolved_metrics == []

    assert %Metric{type: "trend", metadata: %{"data" => %{"future" => true}}} =
             report.metrics["metric"]

    samples = Enum.to_list(Import.samples(path))

    assert [
             %Sample{
               seq: 0,
               timestamp_ns: 123_456_789,
               tags_present?: true,
               tags: %{"ステータス" => "200", "name" => ""},
               metadata: %{"data" => %{"future" => [1, nil]}}
             },
             %Sample{seq: 1, timestamp_ns: -1, tags: nil, tags_present?: true},
             %Sample{seq: 2, timestamp_ns: -1, tags: nil, tags_present?: true}
           ] = samples

    for size <- [1, 7, 64, 4096] do
      assert Enum.to_list(Import.samples(path, chunk_bytes: size)) == samples
    end
  end

  @tag :tmp_dir
  test "preserves missing, null, and empty tags and reports unresolved metrics", %{tmp_dir: dir} do
    time = "1969-12-31T20:30:00.1-03:30"
    path = fixture(dir, [point(time, "z"), point(time, "a", %{"tags" => %{}})])

    assert {:ok, %{unresolved_metrics: ["a", "z"], count: 2, skipped: 0}} = Import.validate(path)

    assert [
             %Sample{timestamp_ns: 100_000_000, tags: nil, tags_present?: false},
             %Sample{timestamp_ns: 100_000_000, tags: %{}, tags_present?: true}
           ] = Enum.to_list(Import.samples(path))
  end

  @tag :tmp_dir
  test "enforces signed nanosecond bounds and RFC3339 field ranges", %{tmp_dir: dir} do
    limits =
      fixture(dir, [
        point("1677-09-21T00:12:43.145224192Z"),
        point("2262-04-11T23:47:16.854775807Z")
      ])

    assert {:ok,
            %{
              min_timestamp_ns: -9_223_372_036_854_775_808,
              max_timestamp_ns: 9_223_372_036_854_775_807
            }} = Import.validate(limits)

    for timestamp <- ["1677-09-21T00:12:43.145224191Z", "2262-04-11T23:47:16.854775808Z"] do
      assert {:error, %ReadError{field: "data.time", reason: :timestamp_out_of_range}} =
               Import.validate(fixture(dir, [point(timestamp)]))
    end

    for timestamp <- [
          "1970-02-31T00:00:00Z",
          "1970-01-01T00:00:00+02:60",
          "1970-01-01T00:00:00.1234567890Z"
        ] do
      assert {:error, %ReadError{field: "data.time", reason: :invalid_timestamp}} =
               Import.validate(fixture(dir, [point(timestamp)]))
    end
  end

  @tag :tmp_dir
  test "distinguishes empty files, declarations-only files, and invalid input", %{tmp_dir: dir} do
    path = fixture(dir, [])
    assert {:error, %ReadError{line: nil, reason: :empty_output}} = Import.validate(path)

    path = fixture(dir, [metric("m")])

    assert {:ok, %{count: 0, min_timestamp_ns: nil, max_timestamp_ns: nil}} =
             Import.validate(path)

    path = fixture(dir, [metric("m"), %{"type" => "Future", "secret" => "example"}])

    assert {:error, %ReadError{line: 2, field: "type", reason: :unsupported_record_type} = error} =
             Import.validate(path)

    assert Exception.message(error) =~ "unsupported k6 record type"
    refute Exception.message(error) =~ "example"

    path = fixture(dir, [metric("m"), "{"])
    assert {:error, %ReadError{line: 2, reason: :invalid_json}} = Import.validate(path)
    assert_raise ReadError, fn -> Enum.to_list(Import.samples(path)) end
  end

  @tag :tmp_dir
  test "reports conflicting definitions and caps tracked names, including unresolved ones", %{
    tmp_dir: dir
  } do
    path = fixture(dir, [metric("m"), metric("m", %{"type" => "counter"})])

    assert {:error, %ReadError{line: 2, reason: :conflicting_metric}} = Import.validate(path)

    assert {:ok, %{skipped: 1, metrics: %{"m" => %Metric{type: "trend"}}}} =
             Import.validate(path, mode: :salvage)

    path = fixture(dir, [point("1970-01-01T00:00:00Z", "a"), metric("b")])

    assert {:error, %ReadError{line: 2, reason: {:too_many_metrics, 1}}} =
             Import.validate(path, mode: :salvage, max_metrics: 1)
  end

  @tag :tmp_dir
  test "salvage skips oversized and malformed records and resumes after CRLF", %{tmp_dir: dir} do
    path =
      fixture(
        dir,
        [
          point(),
          String.duplicate("x", 256),
          point("bad time"),
          point(),
          "{"
        ],
        "\r\n"
      )

    assert {:error, %ReadError{line: 2, reason: {:line_too_large, 128}}} =
             Import.validate(path, chunk_bytes: 7, max_line_bytes: 128)

    options = [mode: :salvage, chunk_bytes: 7, max_line_bytes: 128]

    assert {:ok, %{count: 2, skipped: 3}} = Import.validate(path, options)
    assert Enum.map(Import.samples(path, options), & &1.seq) == [0, 2]
  end

  @tag :tmp_dir
  test "applies row and byte limits and flushes the last partial batch", %{tmp_dir: dir} do
    record = JSON.encode!(point())
    path = fixture(dir, List.duplicate(record, 5))
    sizes = fn opts -> path |> JSONStorage.stream_batches(opts) |> Enum.map(&length/1) end

    assert sizes.(batch_rows: 2) == [2, 2, 1]
    assert sizes.(batch_bytes: 2 * byte_size(record) + 1) == [2, 2, 1]

    assert_raise ReadError, ~r/batch limit/, fn ->
      path |> JSONStorage.stream_batches(batch_bytes: byte_size(record) - 1) |> Enum.to_list()
    end
  end

  @tag :tmp_dir
  test "lazy reads can halt before a damaged record", %{tmp_dir: dir} do
    path = fixture(dir, [point(), "{"])
    assert [%Sample{seq: 0}] = Enum.take(Import.samples(path, chunk_bytes: 1), 1)
    assert [[%Sample{seq: 0}]] = Enum.take(Import.batches(path, batch_rows: 1), 1)
  end

  @tag :tmp_dir
  test "finishes the writer once and aborts the latest writer on failures", %{tmp_dir: dir} do
    path = fixture(dir, [point(), point(), point()])

    assert {:ok, %{count: 3}, ["samples.part"]} =
             Import.write(path, FaultAdapter, dir, %{}, fault: nil, batch_rows: 2)

    assert_received {:append, 0, [0, 1]}
    assert_received {:append, 1, [2]}
    assert_received {:finish, 2}
    refute_received {:abort, _}

    for fault <- [:append, :raise] do
      assert {:error, {:storage, :append, _}} =
               Import.write(path, FaultAdapter, dir, %{}, fault: fault, batch_rows: 2)

      assert_received {:append, 0, [0, 1]}
      assert_received {:append, 1, [2]}
      assert_received {:abort, 1}
      refute_received {:finish, _}
    end

    assert {:error, {:storage, :finish, :eio}} =
             Import.write(path, FaultAdapter, dir, %{}, fault: :finish, batch_rows: 2)

    assert_received {:finish, 2}
    assert_received {:abort, 2}
    assert File.exists?(path)
  end

  @tag :tmp_dir
  test "aborts if a damaged record follows a successful append", %{tmp_dir: dir} do
    path = fixture(dir, [point(), "{"])

    assert {:error, %ReadError{line: 2, reason: :invalid_json}} =
             Import.write(path, FaultAdapter, dir, %{}, fault: nil, batch_rows: 1)

    assert_received {:append, 0, [0]}
    assert_received {:abort, 1}
    refute_received {:finish, _}
  end

  defp fixture(dir, records, separator \\ "\n") do
    path = Path.join(dir, "points.ndjson")

    payload =
      Enum.map_join(records, separator, fn record ->
        if is_binary(record), do: record, else: JSON.encode!(record)
      end)

    File.write!(path, payload)
    path
  end

  defp point(time \\ "1970-01-01T00:00:00Z", name \\ "m", extra \\ %{}) do
    %{
      "type" => "Point",
      "metric" => name,
      "data" => Map.merge(%{"time" => time, "value" => 1}, extra)
    }
  end

  defp metric(name, extra \\ %{}) do
    %{"type" => "Metric", "metric" => name, "data" => Map.merge(%{"type" => "trend"}, extra)}
  end
end
