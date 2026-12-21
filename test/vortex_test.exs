defmodule K6Ex.VortexTest do
  use ExUnit.Case, async: false
  alias K6Ex.{Error, Results}
  @fixture Path.expand("fixtures/k6/success.ndjson", __DIR__)
  @moduletag :tmp_dir

  if System.get_env("K6EX_SKIP_VORTEX") == "1" do
    test "explicit requests fail before creating output when the binding is absent", %{
      tmp_dir: dir
    } do
      refute Code.ensure_loaded?(Vortex)

      assert {:error, %Error{kind: :storage_failure, message: message}} =
               Results.import(@fixture, storage: :vortex, results_dir: dir)

      assert message =~ ":vortex"

      assert {:error, %Error{kind: :storage_failure}} =
               K6Ex.run("missing.js", storage: :vortex, results_dir: dir)

      assert File.ls!(dir) == []
      {:ok, _} = Results.import(@fixture, results_dir: dir)

      {:ok, _} =
        K6Ex.Manifest.create(dir, %{
          "storage" => %{"id" => "vortex", "version" => 1},
          "sample_count" => 1,
          "created_at" => "2099-01-01T00:00:00Z"
        })

      assert {:error, %Error{kind: :storage_failure}} = Results.latest(dir)
    end
  else
    alias K6Ex.{Manifest, Summary, Statistics, ReadError, Baseline}
    alias K6Ex.Storage.Vortex, as: Columnar

    defp pair(path, root, opts \\ []) do
      [json, columnar] =
        for storage <- [:json, :vortex] do
          assert {:ok, run} =
                   Results.import(
                     path,
                     [storage: storage, results_dir: root, batch_rows: 2] ++ opts
                   )

          assert {:ok, reopened} = Results.open(run.path)
          reopened
        end

      assert Results.metrics(columnar) === Results.metrics(json)
      assert Summary.build(columnar) === Summary.build(json)
      assert columnar.manifest["storage"] == Columnar.descriptor()

      assert File.stat!(Path.join(columnar.path, "samples.vortex")).mode |> Bitwise.band(0o777) ==
               0o600

      refute File.exists?(Path.join(columnar.path, "raw.ndjson"))
      assert Enum.to_list(Results.samples(columnar)) === Enum.to_list(Results.samples(json))
      {json, columnar}
    end

    test "all pinned engine fixtures agree across backends and analysis paths", %{tmp_dir: root} do
      for input <- Path.wildcard(Path.join(Path.dirname(@fixture), "*.ndjson")) do
        {j, v} = pair(input, root)

        for opts <- [[], [group_by: "name"], [tags: %{"name" => "fixture"}]] do
          assert Statistics.calculate(j, "http_req_duration", opts) ===
                   Statistics.calculate(v, "http_req_duration", opts)
        end

        assert {:ok, %{"changes" => %{"absolute" => delta}}} =
                 K6Ex.Compare.compare(j, v, metric: "http_req_duration")

        assert delta == 0
      end
    end

    test "lossless tags, metadata, integers, salvage gaps and pushed projections", %{
      tmp_dir: root
    } do
      path = Path.join(root, "custom.ndjson")

      tags = [
        nil,
        %{},
        :absent,
        %{"status" => 200, "name" => nil},
        %{"name" => "λ", "expected_response" => true, "extra" => [1, nil]},
        %{"status" => "200", "name" => "λ", "group" => ""}
      ]

      lines =
        for {tag, i} <- Enum.with_index(tags) do
          time =
            if rem(i, 2) == 0,
              do: "1969-12-31T23:59:59.999999999Z",
              else: "1970-01-01T01:00:00.000000001+01:00"

          data = %{"time" => time, "value" => 9_007_199_254_740_993 + i, "custom" => [nil, "λ"]}
          data = if tag == :absent, do: data, else: Map.put(data, "tags", tag)
          [JSON.encode!(%{type: "Point", metric: "µ", data: data, extra: i}), "\n"]
        end

      bad = ~s({"type":"Point","metric":"µ","data":{}}\n)
      File.write!(path, :zlib.gzip(List.insert_at(lines, 2, bad)))
      {j, v} = pair(path, root, mode: :salvage)
      assert v.manifest["data_state"] == "partial"
      assert Enum.map(Results.samples(v), & &1.seq) == [0, 1, 3, 4, 5, 6]

      for filter <- [
            [],
            [from_ns: -1, until_ns: 1],
            [from_ns: 1],
            [until_ns: 1],
            [from_ns: 0, until_ns: 0],
            [from_ns: -99_999_999_999_999_999_999, until_ns: 99_999_999_999_999_999_999],
            [metric: "µ", tags: %{"name" => "λ", "extra" => [1, nil]}],
            [tags: %{"status" => "200", "group" => ""}],
            [tags: %{"name" => nil}],
            [tags: %{"status" => 200}],
            [tags: %{"expected_response" => true}]
          ],
          fields <- [[:value], [:tags_present?, :metadata], [:seq, :timestamp_ns], [:tags], nil] do
        opts = [fields: fields] ++ filter
        assert Enum.to_list(Results.samples(v, opts)) === Enum.to_list(Results.samples(j, opts))
      end
    end

    test "declarations without samples are a valid file", %{tmp_dir: root} do
      path = Path.join(root, "empty.ndjson")
      File.write!(path, File.stream!(@fixture) |> Enum.take(1))
      {_, run} = pair(path, root)
      assert Enum.empty?(Results.samples(run))
    end

    test "parse failure aborts staged bytes and preserves the source", %{tmp_dir: root} do
      path = Path.join(root, "bad.ndjson")
      File.write!(path, [File.read!(@fixture), "broken\n"])

      assert {:error, %Error{kind: :invalid_output, run: run}} =
               Results.import(path, storage: :vortex, batch_rows: 1, results_dir: root)

      assert File.read!(Path.join(run.path, "raw.ndjson")) == File.read!(path)
      refute File.exists?(Path.join(run.path, "samples.vortex"))
      refute run.manifest["artifacts"]["samples"]
    end

    test "a competing file created after append prevents publication at finish", %{tmp_dir: root} do
      {:ok, writer} = Columnar.open_writer(root, %{}, [])
      {:ok, writer} = Columnar.append(writer, Enum.take(K6Ex.Import.samples(@fixture), 1))
      dest = Path.join(root, "samples.vortex")
      File.write!(dest, "competing writer")
      assert {:error, _} = Columnar.finish(writer)
      :ok = Columnar.abort(writer)
      assert File.read!(dest) == "competing writer"
    end

    test "publication conflict never replaces an existing destination", %{tmp_dir: root} do
      {:ok, run} = Manifest.create(root, %{})
      raw = Path.join(run.path, "raw.ndjson")
      File.cp!(@fixture, raw)
      output = Path.join(run.path, "samples.vortex")
      File.write!(output, "existing")

      assert {:error, %Error{kind: :storage_failure, run: failed}} =
               Results.finalize(run, raw, storage: :vortex)

      assert File.read!(output) == "existing"
      assert File.read!(raw) == File.read!(@fixture)
      assert failed.manifest["artifacts"] == %{"raw" => "raw.ndjson"}
    end

    test "missing rows, unknown versions and truncated files fail closed", %{tmp_dir: root} do
      {_, v} = pair(@fixture, root)
      {:ok, _} = Manifest.update(v, %{"sample_count" => 99})
      assert {:error, %Error{kind: :invalid_output}} = Results.open(v.path)
      {:ok, _} = Manifest.update(v, %{"storage" => %{"id" => "vortex", "version" => 99}})
      assert {:error, %Error{kind: :incompatible_schema}} = Results.open(v.path)
      {:ok, _} = Manifest.update(v, %{})
      stream = Results.samples(v)
      File.write!(Path.join(v.path, "samples.vortex"), "broken")
      assert {:error, %Error{kind: :invalid_output}} = Results.open(v.path)
      assert_raise ReadError, fn -> Enum.take(stream, 1) end
      assert {:error, %Error{kind: :invalid_output}} = Results.latest(root)

      assert {:error, %ReadError{}} =
               Results.reduce_samples(v, [], 0, fn _, n -> {:cont, n + 1} end)
    end

    test "early stops and exceptions release native work and file descriptors", %{tmp_dir: root} do
      path = Path.join(root, "many.ndjson")
      File.write!(path, List.duplicate(File.read!(@fixture), 650))
      {:ok, v} = Results.import(path, storage: :vortex, results_dir: root)
      file = Path.join(v.path, "samples.vortex")
      stream = Results.samples(v, fields: [:seq])
      id = make_ref()

      :ok =
        :telemetry.attach(id, [:vortex, :runtime, :cancelled], &__MODULE__.cancel_event/4, self())

      on_exit(fn -> :telemetry.detach(id) end)

      for _ <- 1..10 do
        assert [%{seq: 0}] = Enum.take(stream, 1)
        assert_raise RuntimeError, fn -> Enum.each(stream, fn _ -> raise "stop" end) end
      end

      assert Enum.count(stream) == 9750
      assert_received {:cancelled, :cursor, :explicit}
      assert released?(file, 100)
    end

    def cancel_event(_, _, meta, pid), do: send(pid, {:cancelled, meta.operation, meta.reason})

    defp released?(file, n) do
      :erlang.garbage_collect()
      stats = Vortex.Runtime.stats()

      if stats.active_jobs == 0 and stats.pending_cleanup == 0 and stats.cursors == 0 and
           stats.writers == 0 and stats.files == 0 and
           not Enum.any?(Path.wildcard("/proc/self/fd/*"), &(File.read_link(&1) == {:ok, file})) do
        true
      else
        if n > 0 do
          Process.sleep(10)
          released?(file, n - 1)
        else
          flunk(inspect(stats))
        end
      end
    end

    @tag :real_k6
    test "run, reopen and baseline a real k6 script", %{tmp_dir: root} do
      path = Path.join(root, "trend.js")

      File.write!(path, """
      import {Trend} from 'k6/metrics';
      const trend = new Trend('custom_latency',true);
      export const options = {iterations: 5};
      export default function() { trend.add(12.5,{name:'test'}); }
      """)

      assert {:ok, v} = K6Ex.run(path, storage: :vortex, results_dir: root, timeout: 15000)
      assert {:ok, saved} = Baseline.save(v, "main", Path.join(root, "baselines"))
      assert Enum.to_list(Results.samples(saved)) === Enum.to_list(Results.samples(v))
      assert Enum.count(Results.samples(saved, metric: "custom_latency")) == 5

      assert {:ok, minimal} =
               K6Ex.run(path, storage: :vortex, retention: :minimal, results_dir: root)

      assert {:ok, reopened} = Results.open(minimal.path)
      assert {:ok, _} = Summary.build(reopened)
      refute File.exists?(Path.join(minimal.path, "samples.vortex"))
    end
  end
end
