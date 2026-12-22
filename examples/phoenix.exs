# A Phoenix application with a slow page, and what k6ex says about it.
#
#     elixir examples/phoenix.exs
#
# Needs k6 in PATH, or `mix k6ex.install` in this directory. The database is a
# temporary SQLite file.

Mix.install([
  {:k6ex, "~> 0.2.0"},
  {:phoenix, "~> 1.8"},
  {:bandit, "~> 1.6"},
  {:ecto_sqlite3, "~> 0.17"}
])

Logger.configure(level: :warning)

database = Path.join(System.tmp_dir!(), "k6ex_example_#{System.os_time()}.db")
Application.put_env(:example, Example.Repo, database: database, pool_size: 1)

Application.put_env(:example, Example.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  secret_key_base: String.duplicate("example-", 8),
  server: false
)

defmodule Example.Repo do
  use Ecto.Repo, otp_app: :example, adapter: Ecto.Adapters.SQLite3
end

defmodule Example.Price do
  use Ecto.Schema

  schema "prices" do
    field(:cents, :integer)
    belongs_to(:product, Example.Product)
  end
end

defmodule Example.Product do
  use Ecto.Schema

  schema "products" do
    field(:name, :string)
    has_one(:price, Example.Price)
  end
end

defmodule Example.Migration do
  use Ecto.Migration

  def change do
    create(table(:products), do: add(:name, :string))

    create table(:prices) do
      add(:cents, :integer)
      add(:product_id, references(:products))
    end

    create(index(:prices, [:product_id]))
  end
end

defmodule Example.Controller do
  use Phoenix.Controller, formats: []
  alias Example.{Product, Repo}

  def index(conn, _) do
    products = Product |> Repo.all() |> with_prices(Application.get_env(:example, :changed))
    text(conn, Enum.map_join(products, "\n", &"#{&1.name} #{&1.price.cents}"))
  end

  # One query for all prices, and after a careless change one for each product.
  defp with_prices(products, nil), do: Repo.preload(products, :price)
  defp with_prices(products, true), do: Enum.map(products, &Repo.preload(&1, :price))
end

defmodule Example.Router do
  use Phoenix.Router, helpers: false

  get("/products", Example.Controller, :index)
end

defmodule Example.Endpoint do
  use Phoenix.Endpoint, otp_app: :example
  plug(Example.Router)
end

defmodule Example.Load do
  use K6Ex.DSL, name: "products"

  options do
    vus 5
    duration "3s"
    threshold "checks", "rate==1"
  end

  scenario do
    get "/products", name: "products"
    check "lists products", status: 200, body_contains: "Product 40"
    sleep {0.01, 0.05}
  end
end

{:ok, _} = Supervisor.start_link([Example.Repo, Example.Endpoint], strategy: :one_for_one)
Ecto.Migrator.up(Example.Repo, 1, Example.Migration, log: false)

for n <- 1..40 do
  product = Example.Repo.insert!(struct(Example.Product, name: "Product #{n}"))
  Example.Repo.insert!(struct(Example.Price, cents: n * 100, product_id: product.id))
end

options = [server: Example.Endpoint, target_alias: "example"]
before = K6Ex.ExUnit.assert_load(Example.Load, options)

Application.put_env(:example, :changed, true)
changed = K6Ex.ExUnit.assert_load(Example.Load, options)

{:ok, summary} = K6Ex.Summary.build(changed)
IO.puts(K6Ex.Summary.text(summary))

{:ok, report} = K6Ex.Report.build(changed, baseline: before, max_regression_percent: 30)
IO.puts("\n" <> K6Ex.Report.markdown(report))
File.rm(database)
