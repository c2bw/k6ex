defmodule K6Ex.TestApp do
  @moduledoc false

  # A small Phoenix application with a CSRF protected login, a JSON API and a
  # LiveView. The endpoint runs without its own HTTP server, as in most test suites.

  defmodule Layouts do
    use Phoenix.Component

    def root(assigns) do
      ~H"""
      <!DOCTYPE html>
      <html>
        <head>
          <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        </head>
        <body>{@inner_content}</body>
      </html>
      """
    end
  end

  defmodule CounterLive do
    use Phoenix.LiveView

    def mount(_params, session, socket) do
      if connected?(socket) and session["user"] == nil,
        do: {:ok, redirect(socket, to: "/login")},
        else: {:ok, assign(socket, count: 0, name: "", loaded: "no", user: session["user"])}
    end

    def render(assigns) do
      ~H"""
      <p>user {@user}</p>
      <button phx-click="increment" phx-value-by="2">count {@count}</button>
      <form phx-change="validate" phx-submit="save"><input name="counter[name]" /></form>
      <p>{@name}</p>
      <p>{@loaded}</p>
      """
    end

    def handle_event("increment", %{"by" => by}, socket),
      do: {:noreply, update(socket, :count, &(&1 + String.to_integer(by)))}

    def handle_event("validate", %{"counter" => %{"name" => name}}, socket),
      do: {:noreply, assign(socket, name: "typing " <> name)}

    def handle_event("save", %{"counter" => %{"name" => name}}, socket),
      do: {:noreply, assign(socket, name: "saved " <> name)}

    def handle_event("load", _, socket) do
      Process.send_after(self(), :loaded, 50)
      {:noreply, socket}
    end

    def handle_event("leave", _, socket), do: {:noreply, push_navigate(socket, to: "/login")}
    def handle_event("crash", _, _socket), do: exit(:shutdown)

    def handle_info(:loaded, socket), do: {:noreply, assign(socket, loaded: "loaded later")}
  end

  # Stands in for an Ecto repository: emits the event Ecto emits for each query.
  defmodule Repo do
    def query(source) do
      :telemetry.execute(
        [:k6ex, :repo, :query],
        %{total_time: 2_000_000, queue_time: 500_000},
        %{source: source}
      )
    end
  end

  defmodule RowComponent do
    use Phoenix.LiveComponent

    def mount(socket), do: {:ok, assign(socket, picked: 0)}

    def render(assigns) do
      ~H"""
      <li id={@id}>
        {@name} picked {@picked}
        <button phx-click="pick" phx-value-by={@step} phx-target={@myself}>+</button>
      </li>
      """
    end

    def handle_event("pick", %{"by" => by}, socket),
      do: {:noreply, update(socket, :picked, &(&1 + String.to_integer(by)))}
  end

  defmodule ShopLive do
    use Phoenix.LiveView
    alias Phoenix.LiveView.JS

    def mount(_params, _session, socket) do
      {:ok,
       socket
       |> assign(rows: [{1, "apple"}, {2, "pear"}, {3, "plum"}], sort: "none", saved: "", js: "")
       |> allow_upload(:photo, accept: ~w(.txt), max_file_size: 200_000, chunk_size: 60_000)}
    end

    def handle_params(params, _uri, socket),
      do: {:noreply, assign(socket, sort: params["sort"] || "none")}

    def render(assigns) do
      ~H"""
      <h1>Shop sort {@sort}</h1>
      <p :for={{id, name} <- @rows} :key={id} id={"row-#{id}"}>[{id}:{name}]</p>
      <ul>
        <.live_component
          :for={{id, name} <- @rows}
          module={K6Ex.TestApp.RowComponent}
          id={"item-#{id}"}
          name={name}
          step={id}
        />
      </ul>
      <button id="reverse" phx-click="reverse">reverse</button>
      <button id="drop" phx-click="drop">drop</button>
      <button id="js" phx-click={JS.push("js", value: %{n: 7}) |> JS.hide()}>js</button>
      <.link id="sort" patch="/shop?sort=name">sort</.link>
      <.link id="cart" navigate="/cart">cart</.link>
      <.link id="counter" navigate="/counter">counter</.link>
      <form id="upload" phx-change="validate" phx-submit="save">
        <.live_file_input upload={@uploads.photo} />
      </form>
      <p>{@saved} {@js}</p>
      """
    end

    def handle_event("reverse", _, socket),
      do: {:noreply, update(socket, :rows, &Enum.reverse/1)}

    def handle_event("drop", _, socket), do: {:noreply, update(socket, :rows, &tl/1)}
    def handle_event("js", %{"n" => n}, socket), do: {:noreply, assign(socket, js: "js #{n}")}
    def handle_event("validate", _, socket), do: {:noreply, socket}

    def handle_event("save", _, socket) do
      saved =
        consume_uploaded_entries(socket, :photo, fn %{path: path}, entry ->
          {:ok, "#{entry.client_name} #{File.stat!(path).size}"}
        end)

      {:noreply, assign(socket, saved: "saved " <> Enum.join(saved, ","))}
    end
  end

  defmodule CartLive do
    use Phoenix.LiveView
    def mount(_params, _session, socket), do: {:ok, assign(socket, paid: false)}

    def render(assigns) do
      ~H"""
      <h1>Cart</h1>
      <button id="pay" phx-click="pay">pay</button>
      <p :if={@paid}>paid</p>
      """
    end

    def handle_event("pay", _, socket) do
      for _ <- 1..3, do: K6Ex.TestApp.Repo.query("payments")
      {:noreply, assign(socket, paid: true)}
    end
  end

  defmodule RoomChannel do
    use Phoenix.Channel

    def join("room:" <> _, %{"secret" => "yes"}, socket), do: {:ok, %{}, socket}
    def join(_, _, _), do: {:error, %{reason: "no"}}

    def handle_in("echo", payload, socket), do: {:reply, {:ok, payload}, socket}

    def handle_in("shout", payload, socket) do
      broadcast!(socket, "shouted", Map.put(payload, "by", socket.assigns.user))
      {:noreply, socket}
    end
  end

  defmodule UserSocket do
    use Phoenix.Socket
    channel("room:*", K6Ex.TestApp.RoomChannel)
    def connect(%{"user" => user}, socket, _), do: {:ok, assign(socket, :user, user)}
    def connect(_, _, _), do: :error
    def id(_), do: nil
  end

  defmodule Controller do
    use Phoenix.Controller, formats: []

    def login(conn, _) do
      html(conn, """
      <form action="/login" method="post">
        <input type="hidden" name="_csrf_token" value="#{Plug.CSRFProtection.get_csrf_token()}">
        <input name="user[email]"><input name="user[password]" type="password">
      </form>
      """)
    end

    def authenticate(conn, %{"user" => %{"email" => email, "password" => "s3cret & safe"}}) do
      conn |> put_session("user", email) |> redirect(to: "/home")
    end

    def authenticate(conn, _), do: redirect(conn, to: "/login")

    def old_counter(conn, _), do: redirect(conn, to: "/counter")

    def home(conn, _), do: html(conn, "<h1>Welcome #{get_session(conn, "user")}</h1>")

    def create(conn, params) do
      conn
      |> put_status(201)
      |> put_resp_header("x-request-token", "Hdr/1")
      |> json(%{data: %{id: "a/b c", big: 9_007_199_254_740_993, echo: params}})
    end

    def show(conn, %{"id" => id}) do
      json(conn, %{id: id, token: conn |> get_req_header("authorization") |> List.first()})
    end

    def update(conn, params),
      do: json(conn, %{method: conn.method, params: Map.drop(params, ["id"])})

    def raw(conn, _) do
      {:ok, body, conn} = read_body(conn)
      text(conn, "raw:" <> body)
    end

    def queries(conn, %{"n" => n}) do
      K6Ex.TestApp.Repo.query("products")

      # Tasks started by the request count as part of it.
      Task.await(
        Task.async(fn ->
          for _ <- 1..String.to_integer(n)//1, do: K6Ex.TestApp.Repo.query("prices")
        end)
      )

      text(conn, "done")
    end

    def slow(conn, _) do
      Process.sleep(60)
      text(conn, "slow")
    end
  end

  defmodule Router do
    use Phoenix.Router, helpers: false
    import Phoenix.LiveView.Router

    pipeline :browser do
      plug(:accepts, ["html"])
      plug(:fetch_session)
      plug(:put_root_layout, html: {K6Ex.TestApp.Layouts, :root})
      plug(:protect_from_forgery)
    end

    scope "/" do
      pipe_through(:browser)
      get("/login", Controller, :login)
      post("/login", Controller, :authenticate)
      get("/home", Controller, :home)
      get("/old-counter", Controller, :old_counter)
      live "/counter", CounterLive

      live_session :shop do
        live "/shop", ShopLive
        live "/cart", CartLive
      end
    end

    scope "/api" do
      post("/items", Controller, :create)
      get("/items/:id", Controller, :show)
      put("/items/:id", Controller, :update)
      patch("/items/:id", Controller, :update)
      delete("/items/:id", Controller, :update)
      post("/raw", Controller, :raw)
      get("/slow", Controller, :slow)
      get("/queries/:n", Controller, :queries)
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :k6ex

    @session [store: :cookie, key: "_k6ex_test", signing_salt: "k6ex-session"]
    socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])

    socket("/socket", K6Ex.TestApp.UserSocket, websocket: true)

    plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: JSON)
    plug(Plug.Session, @session)
    plug(K6Ex.TestApp.Router)
  end

  def config do
    [
      adapter: Bandit.PhoenixAdapter,
      secret_key_base: String.duplicate("k6ex-test-", 8),
      live_view: [signing_salt: "k6ex-live-view"],
      pubsub_server: K6Ex.TestApp.PubSub,
      render_errors: [formats: [html: __MODULE__.Errors, json: __MODULE__.Errors], layout: false],
      server: false
    ]
  end

  defmodule Errors do
    def render(template, _), do: Phoenix.Controller.status_message_from_template(template)
  end
end
