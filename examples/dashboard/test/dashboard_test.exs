defmodule DashboardTest do
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias K6Ex.{FakeS3, Results}

  @endpoint DashboardWeb.Endpoint
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:dashboard, :sources, [dir])

    Application.put_env(
      :dashboard,
      :cache_dir,
      Path.join(dir, "../cache-#{System.unique_integer([:positive])}")
    )

    %{conn: build_conn()}
  end

  defp run!(dir, label, opts \\ []) do
    input = Path.join(System.tmp_dir!(), "dashboard-#{System.unique_integer([:positive])}")
    Demo.write!(input, [requests: 2_000, minutes: 2] ++ opts)

    {:ok, run} =
      Results.import(input, results_dir: dir, label: label, storage: opts[:storage] || :json)

    File.rm!(input)
    run
  end

  # Charts wait for each other's data.
  defp ready(view), do: render_async(view, 20_000) && render_async(view, 20_000)

  test "an empty directory says what to do", %{conn: conn, tmp_dir: dir} do
    {:ok, view, html} = live(conn, "/")
    assert html =~ "Loading runs"
    html = ready(view)
    assert html =~ "No runs in"
    assert html =~ dir
    assert html =~ "mix k6ex.run"
  end

  test "lists, searches and pages runs, and keeps the baseline", %{conn: conn, tmp_dir: dir} do
    run = run!(dir, "release <b>7</b>")
    File.mkdir_p!(Path.join(dir, "broken"))
    # More than one page. The manifest is all that a list reads.
    for n <- 1..30 do
      copy = Path.join(dir, "copy#{n}")
      File.mkdir_p!(copy)

      manifest = %{
        run.manifest
        | "id" => "copy#{n}",
          "label" => "nightly #{n}",
          "created_at" => "2025-01-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z"
      }

      File.write!(Path.join(copy, "manifest.json"), JSON.encode!(manifest))
    end

    {:ok, view, _} = live(conn, "/")
    html = ready(view)
    assert html =~ "release &lt;b&gt;7&lt;/b&gt;"
    assert html =~ "Page 1 of 2, 32 runs"
    assert html =~ "nightly 30" and not (html =~ "nightly 5<")
    html = view |> element("a", "Older") |> render_click()
    assert html =~ "nightly 5<"
    assert html =~ "Its manifest is missing or damaged"

    html = view |> form("#search", search: "NIGHTLY 12") |> render_change()
    assert html =~ "nightly 12" and not (html =~ "nightly 13")
    view |> element("#run-copy12 a", "Use as baseline") |> render_click()
    html = view |> form("#search", search: "release") |> render_change()
    assert html =~ "Baseline: <strong>nightly 12</strong>"
    assert html =~ "/compare?baseline=0%2Fcopy12&amp;run=0%2F#{run.id}"
    assert view |> form("#search", search: "zzz") |> render_change() =~ "No run matches"
  end

  test "shows a run and filters its charts", %{conn: conn, tmp_dir: dir} do
    for storage <- [:json, :vortex] do
      run = run!(dir, "shop", storage: storage)
      {:ok, view, _} = live(conn, "/runs/0/#{run.id}")
      html = ready(view)

      for text <- [
            "No verdict",
            "Imported samples do not say",
            "2,000",
            "Response time",
            "Throughput",
            "Virtual users",
            "Distribution of response times",
            "checkout",
            "Exact percentiles of 2,000 samples"
          ],
          do: assert(html =~ text, "#{storage}: #{text}")

      assert html =~ ~s(<path d="M)
      view |> element("#filters") |> render_change(%{endpoint: "checkout", window: "10"})
      assert_patch(view, "/runs/0/#{run.id}?endpoint=checkout&window=10")
      filtered = ready(view)
      assert filtered =~ ~s(<option value="10" selected)

      assert filtered =~ "Virtual users and dropped iterations belong to the whole test"

      # Unknown values from the address fall back.
      {:ok, view, _} = live(conn, "/runs/0/#{run.id}?endpoint=nothing&window=7")
      assert ready(view) =~ "No samples for this selection"
    end
  end

  test "compares two runs and applies the limit", %{conn: conn, tmp_dir: dir} do
    a = run!(dir, "before")
    b = run!(dir, "after", seed: 2, slower: %{"checkout" => 3.0}, storage: :vortex)
    {:ok, view, _} = live(conn, "/compare?baseline=0/#{a.id}&run=0/#{b.id}")
    html = ready(view)
    # Imported runs do not record their load, and the page must not hide that.
    assert html =~ "Not comparable"
    assert html =~ "profile is missing or differs"
    assert html =~ "p95 of checkout grew by"
    assert html =~ "Exact percentiles of 4,000 samples"
    view |> element("#limit") |> render_change(%{limit: "900"})
    refute ready(view) =~ "p95 of checkout grew by"
  end

  test "addresses cannot leave the sources", %{conn: conn} do
    for path <- [
          "/runs/0/missing",
          "/runs/7/x",
          "/runs/x/y",
          "/runs/0/..%2F..%2Fetc",
          "/runs/0/%2Fetc",
          "/runs/-1/x",
          "/compare",
          "/compare?baseline=0/../x&run=0/y"
        ] do
      {:ok, view, _} = live(conn, path)
      assert ready(view) =~ "not available", path
    end

    assert {:error, %{kind: :not_found}} = Dashboard.Runs.open("0/..")
    assert {:error, %{kind: :not_found}} = Dashboard.Runs.open("0/../../etc")
    assert {:error, %{kind: :not_found}} = Dashboard.Runs.open(nil)
  end

  test "reads object storage and downloads only when asked", %{conn: conn, tmp_dir: dir} do
    s3 = FakeS3.start!()
    run = run!(dir, "remote")
    {:ok, _} = Results.publish(run, [destination: "s3://bucket/shop"] ++ s3.options)
    {key, secret} = s3.options[:credentials]

    env = %{
      "AWS_ENDPOINT_URL" => s3.options[:endpoint],
      "AWS_ACCESS_KEY_ID" => key,
      "AWS_SECRET_ACCESS_KEY" => secret
    }

    System.put_env(env)
    on_exit(fn -> Enum.each(Map.keys(env), &System.delete_env/1) end)
    Application.put_env(:dashboard, :sources, [dir, "s3://bucket/shop/"])

    {:ok, view, _} = live(conn, "/?source=1")
    assert ready(view) =~ "/runs/1/#{run.id}"

    {:ok, compare, _} = live(conn, "/compare?baseline=0/#{run.id}&run=1/#{run.id}")
    assert ready(compare) =~ "Download them on"

    FakeS3.requests(s3)
    {:ok, view, _} = live(conn, "/runs/1/#{run.id}")
    html = ready(view)
    assert html =~ "must be downloaded"
    assert html =~ "2,000"
    refute Enum.any?(FakeS3.requests(s3), fn {_, key, _} -> key =~ "samples" end)
    view |> element("button", "Download") |> render_click()
    html = ready(view)
    assert html =~ "Response time"
    refute html =~ "must be downloaded"
    refute html =~ secret
  end

  test "a new query stops the one before, and leaving stops all", %{conn: _} do
    test = self()

    socket = %Phoenix.LiveView.Socket{
      transport_pid: test,
      assigns: %{__changed__: %{}},
      private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }

    slow = fn name ->
      fn ->
        send(test, {name, self()})
        Process.sleep(:infinity)
      end
    end

    socket = DashboardWeb.Async.load(socket, :chart, slow.(:first))
    assert_receive {:first, first}
    ref = Process.monitor(first)
    socket = DashboardWeb.Async.load(socket, :chart, slow.(:second))
    assert_receive {:DOWN, ^ref, _, _, _}
    assert_receive {:second, second}
    assert socket.assigns.results.chart == :loading

    # The late notice of the first does not touch the second.
    assert DashboardWeb.Async.store(socket, :chart, {:exit, {:shutdown, :cancel}}) == socket
    assert Process.alive?(second)
    assert {:links, links} = Process.info(second, :links)
    assert test in links
    Process.unlink(second)
    Process.exit(second, :kill)
  end
end
