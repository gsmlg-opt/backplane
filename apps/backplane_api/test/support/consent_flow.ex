defmodule Backplane.Api.ConsentFlow do
  @moduledoc false
  import ExUnit.Assertions
  import Phoenix.ConnTest
  @endpoint Backplane.Api.Endpoint

  def finish_login(conn) do
    path = redirected_to(conn, 303)
    assert String.starts_with?(path, "/oauth/consent?")
    consent = conn |> recycle() |> get(path)

    if consent.status == 200 do
      form =
        html_response(consent, 200)
        |> Floki.parse_document!()
        |> Floki.find("#oauth-consent-form input")

      values =
        Map.new(form, fn input ->
          {[name], [value]} = {Floki.attribute(input, "name"), Floki.attribute(input, "value")}
          {name, value}
        end)

      consent |> recycle() |> post("/oauth/consent", Map.put(values, "decision", "allow"))
    else
      consent
    end
  end
end
