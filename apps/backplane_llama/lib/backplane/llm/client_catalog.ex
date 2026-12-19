defmodule Backplane.LLM.ClientCatalog do
  @moduledoc """
  Manage per-client selections of existing Backplane routes.

  A manual entry never creates an alias. Its slug is already a callable model ID.
  An imported Codex snapshot keeps its original routing identity and any explicit
  edits separate from the provider's copy.
  """

  alias Backplane.LLM.{CodexCatalog, CodexCatalogEntry, ModelCatalog}
  alias Backplane.Repo

  @clients [:codex, :sigma, :synapsis]
  @max_bytes 4 * 1024 * 1024
  @max_i64 9_223_372_036_854_775_807

  def clients, do: @clients
  def max_bytes, do: @max_bytes

  def protocols(:sigma), do: [:openai_responses, :anthropic_messages]
  def protocols(client) when client in [:codex, :synapsis], do: [:openai_responses]

  @doc "Index each route once, using Responses for the form defaults on dual-protocol models."
  def choices(client) do
    for protocol <- protocols(client),
        target <- ModelCatalog.for_protocol(protocol),
        valid_slug?(target.id),
        client != :synapsis or String.length(target.id) <= 1024,
        reduce: %{} do
      choices ->
        choice = %{
          id: target.id,
          name: target.name,
          metadata: target.metadata,
          protocols: [protocol]
        }

        Map.update(choices, target.id, choice, &%{&1 | protocols: &1.protocols ++ [protocol]})
    end
  end

  @doc "Saved models, including hidden and temporarily unavailable routes, for administration."
  def rows(client, choices) do
    for entry <- CodexCatalog.list(client) do
      target = choices[entry.public_model_id]
      imported = is_map(entry.metadata["codex_raw"])

      available =
        if imported,
          do: match?({:ok, _}, CodexCatalog.effective_entry(entry)),
          else: CodexCatalog.manual?(entry) and not is_nil(target)

      %{
        id: entry.id,
        entry: entry,
        model: CodexCatalog.descriptor(entry, target),
        imported: imported,
        protocols:
          if(imported, do: [:openai_responses], else: (target && target.protocols) || []),
        status:
          cond do
            not available -> :unavailable
            entry.enabled -> :published
            true -> :hidden
          end
      }
    end
  end

  @doc """
  A copied provider snapshot must remain callable when its Codex-only alias is
  disabled. Use the provider-qualified route and show it before saving the copy.
  """
  def copy_model(%{imported: true, model: model, entry: entry}),
    do: Map.put(model, "slug", entry.source_model)

  def copy_model(%{model: model}), do: model

  @doc "Save only changed fields so subsequent upstream refreshes can still update the others."
  def save(client, entry, model) when client in @clients and is_map(model) do
    slug = model["slug"]

    with :ok <- validate(model, client),
         :ok <- editable(client, entry, slug),
         {:ok, base, metadata} <- source(client, entry, slug) do
      overrides = Map.reject(model, fn {key, value} -> Map.fetch(base, key) == {:ok, value} end)

      metadata =
        if metadata["codex_raw"],
          do: Map.put(metadata, "catalog_overrides", overrides),
          else: %{"catalog_model" => Map.put(overrides, "slug", slug)}

      if entry do
        entry
        |> CodexCatalogEntry.changeset(attributes(model, metadata))
        |> CodexCatalogEntry.lock()
        |> Repo.update(stale_error_field: :updated_at)
      else
        insert(client, model, metadata)
      end
    end
  end

  defp editable(_client, nil, _slug), do: :ok
  defp editable(client, %{catalog: client, public_model_id: slug}, slug), do: :ok
  defp editable(_, _, _), do: {:error, :invalid_route}

  defp source(:codex, %{metadata: %{"codex_raw" => raw} = metadata}, _slug),
    do: {:ok, raw, metadata}

  defp source(client, _entry, slug) do
    case choices(client)[slug] do
      nil -> {:error, :invalid_route}
      target -> {:ok, CodexCatalog.template(target), %{}}
    end
  end

  @doc "Read a Codex ModelsResponse from an export or a pasted response."
  def decode(json) when byte_size(json) <= @max_bytes do
    with true <- String.valid?(json),
         {:ok, %{"models" => models}} when is_list(models) and models != [] <-
           Formata.JSON.decode(json) do
      {:ok, models}
    else
      _ -> {:error, :invalid_catalog}
    end
  end

  def decode(_), do: {:error, :too_large}

  @doc "Check the whole batch before writing. Existing slugs are never overwritten."
  def review(client, models) when is_list(models) and models != [] do
    available = choices(client)
    existing = MapSet.new(CodexCatalog.list(client), & &1.public_model_id)

    models
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn {model, index}, {:ok, seen} ->
      with :ok <- validate(model, client) do
        slug = model["slug"]

        cond do
          MapSet.member?(seen, slug) ->
            {:halt, {:error, {:duplicate, slug}}}

          not Map.has_key?(available, slug) and not MapSet.member?(existing, slug) ->
            {:halt, {:error, {:unavailable, slug}}}

          true ->
            {:cont, {:ok, MapSet.put(seen, slug)}}
        end
      else
        {:error, field} -> {:halt, {:error, {:invalid_model, index, field}}}
      end
    end)
    |> case do
      {:ok, _} ->
        {skipped, new} = Enum.split_with(models, &MapSet.member?(existing, &1["slug"]))
        {:ok, %{new: new, skipped: skipped}}

      error ->
        error
    end
  end

  def review(_client, _models), do: {:error, :invalid_catalog}

  @doc "Recheck the reviewed additions and import them in a single transaction."
  def import_new(client, models) do
    with {:ok, %{new: ^models}} <- review(client, models) do
      Repo.transaction(fn ->
        Enum.each(models, fn model ->
          case insert(client, model, %{"catalog_model" => model}) do
            {:ok, _} -> :ok
            {:error, _} -> Repo.rollback(:conflict)
          end
        end)

        length(models)
      end)
    else
      {:ok, _} -> {:error, :conflict}
      error -> error
    end
  end

  defp insert(client, model, metadata) do
    %CodexCatalogEntry{catalog: client, enabled: true}
    |> CodexCatalogEntry.changeset(
      Map.merge(attributes(model, metadata), %{
        public_model_id: model["slug"],
        source_model: model["slug"]
      })
    )
    |> Repo.insert()
  end

  defp attributes(model, metadata) do
    %{
      display_name: model["display_name"],
      description: model["description"],
      priority: Map.get(model, "priority", 100),
      metadata: metadata
    }
  end

  defp validate(%{"slug" => slug} = model, client) do
    name = model["display_name"]
    levels = Map.get(model, "supported_reasoning_levels", [])
    default = model["default_reasoning_level"]
    inputs = model["input_modalities"]
    priority = Map.get(model, "priority", 100)
    context = model["context_window"]

    cond do
      not valid_slug?(slug) or (client == :synapsis and String.length(slug) > 1024) ->
        {:error, :slug}

      Map.has_key?(model, "display_name") and
          (not is_binary(name) or String.trim(name) == "" or
             (client == :synapsis and String.length(name) > 255)) ->
        {:error, :display_name}

      not is_nil(model["description"]) and not is_binary(model["description"]) ->
        {:error, :description}

      not is_integer(priority) or priority not in 0..2_147_483_647 ->
        {:error, :priority}

      not is_nil(context) and context not in 1..@max_i64 ->
        {:error, :context_window}

      Map.has_key?(model, "input_modalities") and
          (not is_list(inputs) or inputs == [] or
             not Enum.all?(inputs, &(&1 in ~w(text image audio)))) ->
        {:error, :input_modalities}

      not is_list(levels) or not Enum.all?(levels, &valid_level?/1) ->
        {:error, :supported_reasoning_levels}

      not is_nil(default) and not Enum.any?(levels, &(&1["effort"] == default)) ->
        {:error, :default_reasoning_level}

      contains_null_byte?(model) ->
        {:error, :invalid_text}

      true ->
        validate_wire_fields(model)
    end
  end

  defp validate(_, _), do: {:error, :slug}

  # Codex rejects the entire response if a required ModelInfo field has the
  # wrong type. Omitted fields inherit defaults from the selected route.
  defp validate_wire_fields(model) do
    tools = Map.get(model, "experimental_supported_tools", [])

    cond do
      Map.get(model, "shell_type", "unified_exec") not in ~w(unified_exec disabled default local shell_command) ->
        {:error, :shell_type}

      Map.get(model, "visibility", "list") not in ~w(list hide none) ->
        {:error, :visibility}

      not is_boolean(Map.get(model, "supported_in_api", true)) ->
        {:error, :supported_in_api}

      not is_boolean(Map.get(model, "support_verbosity", false)) ->
        {:error, :support_verbosity}

      not is_list(tools) or not Enum.all?(tools, &is_binary/1) ->
        {:error, :experimental_supported_tools}

      Map.has_key?(model, "truncation_policy") and
          not valid_truncation?(model["truncation_policy"]) ->
        {:error, :truncation_policy}

      true ->
        :ok
    end
  end

  defp valid_truncation?(%{"mode" => mode, "limit" => limit}),
    do: mode in ~w(bytes tokens) and limit in 1..@max_i64

  defp valid_truncation?(_), do: false

  # PostgreSQL text and JSONB reject null bytes, even in extension fields.
  defp contains_null_byte?(value) when is_binary(value), do: String.contains?(value, <<0>>)

  defp contains_null_byte?(value) when is_list(value),
    do: Enum.any?(value, &contains_null_byte?/1)

  defp contains_null_byte?(value) when is_map(value),
    do:
      Enum.any?(value, fn {key, val} -> contains_null_byte?(key) or contains_null_byte?(val) end)

  defp contains_null_byte?(_), do: false

  defp valid_level?(%{"effort" => effort} = level),
    do:
      is_binary(effort) and String.trim(effort) != "" and
        is_binary(Map.get(level, "description", ""))

  defp valid_level?(_), do: false

  defp valid_slug?(value),
    do: is_binary(value) and value != "" and not String.match?(value, ~r/\s/u)
end
