defmodule Backplane.Memory.ModelRoutes do
  @moduledoc "Local routing checks for Memory. No provider inference or credential lookup."

  alias Backplane.LLM.{ModelAlias, ModelResolver, ProtocolRoute, ProviderModelSurface}

  def processing_models(api) do
    protocol = ProtocolRoute.client_protocol("/v1/" <> api)

    routes =
      ProviderModelSurface.list_enabled(surface(api))
      |> Enum.filter(&(protocol in &1.provider_api.native_protocols))
      |> Enum.map(fn surface ->
        model = surface.provider_model
        model.provider.name <> "/" <> model.model
      end)

    aliases = for entry <- ModelAlias.list(), entry.target in routes, do: entry.alias
    %{routes: routes, aliases: aliases}
  end

  def processing_route(_api, nil), do: :unset
  def processing_route(api, model), do: processing_route(api, model, processing_models(api))

  def processing_route(api, model, models) do
    with {:ok, provider, raw} <- ModelResolver.resolve(surface(api), model),
         true <- (provider.name <> "/" <> raw) in models.routes do
      {:ok, provider.name, raw}
    else
      _ -> :unavailable
    end
  end

  defp surface("responses"), do: :openai
  defp surface("messages"), do: :anthropic
end
