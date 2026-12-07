defmodule Backplane.LLM.Images do
  @moduledoc "Owner-bound, persistent image operations for the managed MCP service."
  alias Backplane.LLM.Images.{Assets, Backend, Operation, Operations, Policy}

  defdelegate upload(bytes, mime, auth), to: Assets
  defdelegate read(id, variant, auth), to: Assets
  defdelegate read(id, variant, auth, max_bytes), to: Assets

  def available?(action) when action in [:generate, :edit],
    do: Policy.accepting?() and Backend.available?(action)

  def available?(action) when action in [:get_result, :cancel], do: Policy.enabled?()

  def available?(action, auth) do
    match?({:ok, _}, Policy.authorize(auth, action)) and route_available?(action, auth)
  end

  defp route_available?(action, %{resource: {:endpoint, name, :mcp}})
       when action in [:generate, :edit] do
    with true <- Policy.accepting?(), {:ok, endpoint} <- Backplane.Endpoints.active(name, :mcp) do
      Backend.available?(action, endpoint.models)
    else
      _ -> false
    end
  end

  defp route_available?(action, _), do: available?(action)

  def call(action, args, auth) when is_map(args) do
    result =
      with {:ok, owner} <- Policy.authorize(auth, action) do
        case action do
          a when a in [:generate, :edit] ->
            Operations.submit(a, args, auth, owner)

          :get_result ->
            with true <- is_boolean(Map.get(args, "include_preview", true)),
                 {:ok, op} <- Operations.lookup(args, owner),
                 :ok <- Policy.model(auth, op.route) do
              {:ok, op}
            else
              false -> {:error, :invalid_arguments}
              error -> error
            end

          :cancel ->
            Operations.cancel(args, auth, owner)
        end
      end

    case result do
      {:ok, op} -> receipt(op)
      {:error, code} -> {:error, rejection(action, code)}
    end
  end

  def call(action, _, _), do: {:error, rejection(action, :invalid_arguments)}

  defp receipt(%Operation{} = op) do
    base = %{
      "schema_version" => 1,
      "operation_id" => op.id,
      "operation" => op.action,
      "client_reference" => op.relations["client_reference"],
      "status" => op.status,
      "assets" => [],
      "provider" => op.route["provider"],
      "model" => op.route["model"],
      "backend" => op.route["backend"],
      "usage" => op.usage,
      "usage_source" => if(op.usage, do: "upstream", else: "unavailable"),
      "created_at" => DateTime.to_iso8601(op.inserted_at),
      "updated_at" => DateTime.to_iso8601(op.updated_at),
      "idempotency_expires_at" => DateTime.to_iso8601(op.expires_at),
      "submission_state" => op.submission_state,
      "request_id" => op.request_id,
      "error" => nil,
      "cancellation" => %{
        "requested" => op.cancel_requested_at != nil,
        "local_cancelled" => op.status == "cancelled",
        "upstream_confirmed" => false
      }
    }

    case op.status do
      "succeeded" ->
        case Assets.fetch(op.output_id, op.owner) do
          {:ok, asset} ->
            {:ok,
             %{
               base
               | "assets" => [
                   Assets.describe(asset)
                   |> Map.put("inputs", Map.delete(op.relations, "client_reference"))
                 ]
             }}

          {:error, code} ->
            {:error, %{base | "error" => error(code, op.submission_state)}}
        end

      status when status in ["failed", "unknown_outcome"] ->
        {:error, %{base | "error" => error(op.error_code, op.submission_state)}}

      "cancelled" ->
        {:ok, base}

      _ ->
        {:ok, Map.put(base, "retry_after_ms", 3000)}
    end
  end

  defp rejection(action, code),
    do: %{
      "schema_version" => 1,
      "operation_id" => nil,
      "operation" => to_string(action),
      "status" => "rejected",
      "assets" => [],
      "provider" => nil,
      "model" => nil,
      "backend" => nil,
      "usage" => nil,
      "usage_source" => "unavailable",
      "error" => error(code, "not_attempted"),
      "cancellation" => nil,
      "submission_state" => "not_attempted",
      "created_at" => nil,
      "updated_at" => nil
    }

  defp error(code, state) do
    recovery =
      if state == "not_attempted",
        do: "Check the request, configuration and permissions.",
        else: "Query this operation. Starting a new generation may incur a second charge."

    %{"code" => to_string(code), "submission_state" => state, "recovery" => recovery}
  end
end
