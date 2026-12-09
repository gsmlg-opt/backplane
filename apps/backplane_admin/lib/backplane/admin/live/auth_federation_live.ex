defmodule Backplane.Admin.AuthFederationLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.Accounts
  alias Backplane.Accounts.AuthProvider
  alias Backplane.Admin.Audit
  alias Backplane.Auth.Federation
  alias Backplane.Auth.Federation.Provider
  alias Backplane.Settings.{Encryption, Credential}
  alias Backplane.Settings.Credentials.Vault
  alias Backplane.WebOrigins

  @presets %{
    "github" => {"GitHub", "oauth2", "https://github.com"},
    "google" => {"Google", "oidc", "https://accounts.google.com"},
    "apple" => {"Apple", "oidc", "https://appleid.apple.com"}
  }

  @form_keys ~w(slug client_id team_id key_id credential_name outbound_proxy_id)
  @path "/auth/federation"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(current_path: @path, modal_open: false, editing: nil, form: nil, error: nil)
     |> load_providers()}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, load_providers(socket)}

  def handle_event("add", _params, socket) do
    {:noreply, show_form(socket, nil, %{})}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case known_provider(socket, id) do
      %AuthProvider{} = provider ->
        values = %{
          "slug" => provider.slug,
          "outbound_proxy_id" => provider.outbound_proxy_id,
          "client_id" => provider.client_id,
          "team_id" => provider.metadata["team_id"],
          "key_id" => provider.metadata["key_id"]
        }

        {:noreply, show_form(socket, provider, values)}

      _ ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Sign-in provider not found."))}
    end
  end

  def handle_event(
        "select-provider",
        %{"provider" => attrs},
        %{assigns: %{editing: nil}} = socket
      ) do
    {:noreply, show_form(socket, nil, Map.take(attrs, @form_keys))}
  end

  def handle_event("save", %{"provider" => params}, %{assigns: %{modal_open: true}} = socket) do
    editing = socket.assigns.editing
    values = Map.take(params, @form_keys)
    slug = if editing, do: editing.slug, else: values["slug"]

    case save(editing, slug, params) do
      {:ok, provider} ->
        action = if editing, do: "auth_provider.updated", else: "auth_provider.created"
        Audit.record(action, "auth_provider", provider.id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Sign-in provider saved."))
         |> close_form()
         |> load_providers()}

      {:error, reason} ->
        {:noreply, socket |> show_form(editing, values) |> assign(error: error_message(reason))}
    end
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    case known_provider(socket, id) do
      %AuthProvider{slug: slug} ->
        with %AuthProvider{id: ^id} = current <- Accounts.get_auth_provider_by_slug(slug),
             {:ok, provider} <-
               Accounts.update_auth_provider(current, %{enabled: not current.enabled}) do
          action =
            if provider.enabled, do: "auth_provider.enabled", else: "auth_provider.disabled"

          Audit.record(action, "auth_provider", provider.id)
          {:noreply, load_providers(socket)}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, error_message(reason))}

          _ ->
            {:noreply,
             put_flash(socket, :error, dgettext("errors", "Sign-in provider not found."))}
        end

      _ ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Sign-in provider not found."))}
    end
  end

  def handle_event("cancel", _params, socket), do: {:noreply, close_form(socket)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp show_form(socket, editing, values) do
    assign(socket,
      modal_open: true,
      editing: editing,
      form: to_form(values, as: :provider),
      credential_options: credential_options(),
      error: nil
    )
  end

  defp close_form(socket),
    do: assign(socket, modal_open: false, editing: nil, form: nil, error: nil)

  defp load_providers(socket) do
    available = MapSet.new(Federation.providers(), & &1.slug)
    configs = Accounts.list_auth_providers()

    providers =
      Enum.map(configs, fn provider ->
        %{
          id: provider.id,
          slug: provider.slug,
          name: provider.name,
          credential_name: provider.metadata["credential_name"],
          status: status(provider, available),
          enabled: provider.enabled,
          supported: Map.has_key?(@presets, provider.slug)
        }
      end)

    used = MapSet.new(providers, & &1.slug)

    options =
      for {slug, {name, _, _}} <- Enum.sort(@presets),
          !MapSet.member?(used, slug),
          do: {slug, name}

    assign(socket, providers: providers, options: options)
  end

  defp status(%{enabled: false}, _available), do: {dgettext("admin", "Disabled"), :neutral}

  defp status(%{slug: slug}, available) do
    if MapSet.member?(available, slug),
      do: {dgettext("admin", "Configured"), :success},
      else: {dgettext("admin", "Needs setup"), :warning}
  end

  defp known_provider(socket, id) do
    with %{id: ^id, slug: slug, supported: true} <-
           Enum.find(socket.assigns.providers, &(&1.id == id)),
         %AuthProvider{id: ^id} = provider <- Accounts.get_auth_provider_by_slug(slug) do
      provider
    else
      _ -> nil
    end
  end

  defp save(editing, slug, params) do
    with {name, kind, issuer} <- Map.get(@presets, slug),
         {:ok, credential} <- resolve_credential(params["credential_name"]) do
      provider = editing || %AuthProvider{}

      attrs = %{
        slug: slug,
        name: name,
        kind: kind,
        issuer: issuer,
        client_id: params["client_id"],
        outbound_proxy_id: Map.get(params, "outbound_proxy_id", provider.outbound_proxy_id),
        metadata: provider_metadata(provider, slug, params)
      }

      attrs =
        if credential do
          attrs
          |> Map.put(:client_secret, credential)
          |> Map.update!(:metadata, &Map.put(&1, "credential_name", params["credential_name"]))
        else
          attrs
        end

      if validate_config(provider, attrs) do
        if editing,
          do: Accounts.update_auth_provider(provider, attrs),
          else: Accounts.create_auth_provider(attrs)
      else
        {:error, :invalid_configuration}
      end
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp credential_options do
    Vault.list()
    |> Enum.filter(&service_credential?/1)
    |> Enum.map(&{&1.name, &1.name})
  end

  defp resolve_credential(value) when value in [nil, ""], do: {:ok, nil}

  defp resolve_credential(name) when is_binary(name) do
    with %Credential{} = credential <- Vault.get(name),
         true <- service_credential?(credential),
         {:ok, value} when byte_size(value) in 1..16_384 <-
           Encryption.decrypt(credential.encrypted_value) do
      {:ok, value}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp resolve_credential(_name), do: {:error, :invalid_configuration}

  defp service_credential?(%{kind: "service", metadata: metadata}),
    do: Map.get(metadata || %{}, "auth_type") in [nil, "api_key"]

  defp service_credential?(_), do: false

  defp validate_config(provider, attrs) do
    changeset = AuthProvider.changeset(provider, attrs)

    with true <- changeset.valid?,
         candidate = Ecto.Changeset.apply_changes(changeset),
         {:ok, _secret} <- Provider.prepare(%{candidate | enabled: true}) do
      true
    else
      _ -> false
    end
  end

  defp provider_metadata(provider, "apple", params) do
    Map.merge(provider.metadata || %{}, %{
      "team_id" => params["team_id"],
      "key_id" => params["key_id"]
    })
  end

  defp provider_metadata(provider, _slug, _params), do: provider.metadata || %{}

  defp error_message(%Ecto.Changeset{errors: errors}) do
    if Keyword.has_key?(errors, :outbound_proxy_id),
      do: dgettext("errors", "The selected outbound proxy is unavailable."),
      else: error_message(:save_failed)
  end

  defp error_message(:invalid_configuration),
    do:
      dgettext("errors", "Check the selected provider, client ID, and credential configuration.")

  defp error_message(_),
    do: dgettext("errors", "Could not save the provider. Check that it is only configured once.")

  defp callback_url(slug), do: WebOrigins.api_url("/login/providers/#{slug}/callback")
end
