defmodule K6Ex.ProgressTest do
  use ExUnit.Case, async: true

  alias K6Ex.Progress

  @moduletag :tmp_dir

  defp point(metric, value) do
    ~s({"metric":"#{metric}","type":"Point","data":{"time":"2026-01-02T03:04:05.1+01:00",) <>
      ~s("value":#{value},"tags":{"name":"vus"}}}\n)
  end

  test "counts complete lines, however the file is cut" do
    lines =
      ~s({"type":"Metric","data":{"name":"http_reqs"},"metric":"http_reqs"}\n) <>
        point("http_reqs", 1) <>
        point("http_req_failed", 1) <>
        point("http_reqs", 1) <>
        point("http_req_failed", 0) <>
        point("iterations", 1) <> point("vus", 3) <> point("vus", 12)

    initial = %{rest: "", requests: 0, failed: 0, iterations: 0, vus: nil}
    expected = %{rest: "", requests: 2, failed: 1, iterations: 1, vus: 12}

    for size <- [1, 7, 100, byte_size(lines)] do
      chunks =
        for start <- 0..(byte_size(lines) - 1)//size,
            do: binary_part(lines, start, min(size, byte_size(lines) - start))

      assert Enum.reduce(chunks, initial, &Progress.count(&2, &1)) == expected
    end
  end

  test "delivers the number of VUs as an integer, and nil before the first sample", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "raw.ndjson")
    parent = self()
    File.write!(path, point("http_reqs", 1))
    progress = Progress.start(path, &send(parent, {:progress, &1}))
    assert_receive {:progress, %{vus: nil}}, 3_000
    File.write!(path, point("vus", 5), [:append])
    assert_receive {:progress, %{vus: 5}}, 3_000
    File.write!(path, point("vus", "1e+06"), [:append])
    assert_receive {:progress, %{vus: 1_000_000}}, 3_000
    assert Progress.stop(progress) == :ok
  end

  test "reports while a file grows, and a failing callback does no harm", %{tmp_dir: dir} do
    path = Path.join(dir, "raw.ndjson")
    parent = self()
    progress = Progress.start(path, &send(parent, {:progress, &1}))
    File.write!(path, point("http_reqs", 1))
    assert_receive {:progress, %{requests: 1, vus: nil, elapsed_ms: _}}, 3_000
    File.write!(path, point("http_reqs", 1), [:append])
    assert_receive {:progress, %{requests: 2}}, 3_000
    assert Progress.stop(progress) == :ok
    refute Process.alive?(progress)

    failing = Progress.start(path, fn _ -> exit(:shutdown) end)
    Process.sleep(1_200)
    assert Progress.stop(failing) == :ok
    assert Progress.stop(Progress.start(path, nil)) == :ok
  end
end
