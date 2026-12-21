defmodule K6Ex.Phoenix do
  @moduledoc "Steps for Phoenix applications. For LiveView pages, see `K6Ex.live/3`."

  alias K6Ex.Test

  @doc """
  Logs in through an HTML form protected by a CSRF token.

  Loads `path`, reads its `_csrf_token` input, submits `:form` with the token,
  follows the redirect and checks that the session did not land on `path` again.
  k6 keeps the session cookie for the rest of the iteration.

      K6Ex.Phoenix.login(test, "/users/log-in",
        form: %{"user[email]" => K6Ex.env("EMAIL"), "user[password]" => K6Ex.env("PASSWORD")}
      )

  Options:

    * `:form` - the form fields, required
    * `:action` - where the form is submitted, `path` by default
    * `:check` - the label of the check, `"logged in"` by default

  This matches the pages made by `mix phx.gen.auth`. Use a disposable account.
  """
  @spec login(Test.t(), String.t(), keyword()) :: Test.t()
  def login(test, path, options) do
    options = Keyword.validate!(options, [:form, :action, check: "logged in"])
    form = Keyword.fetch!(options, :form)
    form = if is_map(form), do: Map.put(form, "_csrf_token", K6Ex.var("csrf_token")), else: form

    test
    |> K6Ex.get(path, name: "login page")
    |> K6Ex.extract("csrf_token", css: {"input[name='_csrf_token']", "value"})
    |> K6Ex.post(options[:action] || path, form: form, name: "login")
    |> K6Ex.check(options[:check], status: 200, not_path: path)
  end
end
