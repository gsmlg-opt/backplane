defmodule Backplane.Services.Image do
  @moduledoc "MCP tools and known-URI resources for persistent image operations."
  @behaviour Backplane.Services.ManagedService

  alias Backplane.Auth.Resources
  alias Backplane.LLM.Images

  @actions [:generate, :edit, :get_result, :cancel]
  @max_encoded_media_bytes 8 * 1_048_576
  @string %{"type" => "string", "minLength" => 1}
  @nullable %{"type" => ["string", "null"]}
  @positive %{"type" => "integer", "minimum" => 1}
  @boolean %{"type" => "boolean"}
  @submission %{
    "type" => "string",
    "enum" => ~w(not_attempted may_have_been_sent response_received)
  }
  @date %{"type" => "string", "format" => "date-time"}
  @asset_id Map.put(@string, "format", "uuid")
  @descriptions %{
    generate:
      "Generate one image and return an operation receipt. Upload reference bytes to this MCP endpoint's /images/assets path first and pass asset IDs. Poll image::get_result.",
    edit:
      "Edit a target asset into a new image. Use a generated asset ID or upload an image to this MCP endpoint's /images/assets path. Poll image::get_result.",
    get_result:
      "Look up the current image operation by ID or its original idempotency key. Includes an authorized preview by default.",
    cancel: "Cancel a queued operation or request cancellation after submission. Repeat safely."
  }

  @impl true
  def prefix, do: "image"

  @impl true
  def enabled?, do: Backplane.Settings.get("services.image.enabled") == true

  @impl true
  def tools do
    Enum.map(@actions, fn action ->
      %{
        name: "image::#{action}",
        description: Map.fetch!(@descriptions, action),
        annotations: %{
          "readOnlyHint" => action == :get_result,
          "idempotentHint" => action in [:get_result, :cancel],
          "destructiveHint" => false,
          "openWorldHint" => action in [:generate, :edit]
        },
        input_schema: input_schema(action),
        output_schema: receipt_schema(),
        handler: fn arguments, auth -> handle(action, arguments, auth) end
      }
    end)
  end

  def visible_tool?(%{origin: {:managed, "image"}, name: name}, auth), do: visible?(name, auth)
  def visible_tool?(_tool, _auth), do: true

  def media_request?(%{"_json" => requests}) when is_list(requests),
    do: Enum.any?(requests, &media_request?/1)

  def media_request?(%{"method" => "tools/call", "params" => %{"name" => "image::" <> _}}),
    do: true

  # The cache and access recorder inspect the wire request before name resolution.
  def media_request?(%{"method" => "tools/call", "params" => %{"name" => "image__" <> _}}),
    do: true

  def media_request?(%{
        "method" => "resources/read",
        "params" => %{"uri" => "backplane-image:" <> _}
      }),
      do: true

  def media_request?(_), do: false

  defp visible?(name, auth) do
    Enum.any?(@actions, fn action ->
      name == "image::#{action}" and Images.available?(action, auth)
    end)
  end

  defp input_schema(action) when action in [:generate, :edit] do
    props = %{
      "prompt" => Map.put(@string, "maxLength", 32_768),
      "idempotency_key" => Map.put(@string, "maxLength", 256),
      "model" => Map.put(@string, "maxLength", 256),
      "size" => Map.put(@string, "maxLength", 32),
      "quality" => Map.put(@string, "maxLength", 32),
      "background" => %{"type" => "string", "enum" => ~w(opaque transparent auto)},
      "output_format" => %{"type" => "string", "enum" => ~w(png jpeg webp)},
      "reference_images" => %{
        "type" => "array",
        "maxItems" => 5,
        "items" =>
          object(
            %{
              "asset_id" => @asset_id,
              "role" => %{"type" => "string", "enum" => ~w(style content)}
            },
            ~w(asset_id role)
          )
      },
      "client_reference" => Map.put(@string, "maxLength", 256)
    }

    if action == :edit do
      props
      |> Map.merge(%{"target_asset_id" => @asset_id, "mask_asset_id" => @asset_id})
      |> object(~w(prompt idempotency_key target_asset_id))
    else
      object(props, ~w(prompt idempotency_key))
    end
  end

  defp input_schema(:get_result) do
    object(
      %{
        "operation_id" => @asset_id,
        "idempotency_key" => Map.put(@string, "maxLength", 256),
        "include_preview" => %{"type" => "boolean", "default" => true}
      },
      []
    )
    |> Map.put("oneOf", [%{"required" => ["operation_id"]}, %{"required" => ["idempotency_key"]}])
  end

  defp input_schema(:cancel), do: object(%{"operation_id" => @asset_id}, ["operation_id"])

  defp receipt_schema do
    %{
      "type" => "object",
      "properties" => %{
        "schema_version" => %{"type" => "integer", "const" => 1},
        "operation_id" => Map.put(@nullable, "format", "uuid"),
        "operation" => %{"type" => "string", "enum" => ~w(generate edit get_result cancel)},
        "status" => %{
          "type" => "string",
          "enum" =>
            ~w(rejected queued submitting running cancel_requested cancelled succeeded failed unknown_outcome)
        },
        "assets" => %{"type" => "array", "maxItems" => 1, "items" => asset_schema()},
        "submission_state" => @submission,
        "idempotency_expires_at" => @date,
        "request_id" => @nullable,
        "provider" => @nullable,
        "model" => @nullable,
        "backend" => @nullable,
        "error" => %{
          "type" => ["object", "null"],
          "required" => ~w(code submission_state recovery),
          "properties" => %{
            "code" => @string,
            "submission_state" => @submission,
            "recovery" => @string
          }
        },
        "usage" => %{"type" => ["object", "null"]},
        "usage_source" => %{"type" => "string", "enum" => ~w(upstream unavailable)},
        "retry_after_ms" => %{"type" => ["integer", "null"]},
        "cancellation" => %{
          "type" => ["object", "null"],
          "required" => ~w(requested local_cancelled upstream_confirmed),
          "properties" => %{
            "requested" => @boolean,
            "local_cancelled" => @boolean,
            "upstream_confirmed" => @boolean
          }
        },
        "created_at" => @nullable,
        "updated_at" => @nullable
      },
      "required" =>
        ~w(schema_version operation_id status submission_state operation backend provider model assets usage usage_source error cancellation created_at updated_at)
    }
  end

  defp asset_schema do
    media = %{
      "asset_id" => @asset_id,
      "uri" => %{"type" => "string", "format" => "uri"},
      "mime_type" => %{"type" => "string", "enum" => ~w(image/png image/jpeg image/webp)},
      "width" => @positive,
      "height" => @positive,
      "byte_size" => @positive,
      "sha256" => %{"type" => "string", "pattern" => "^[a-f0-9]{64}$"}
    }

    preview = %{"type" => "object", "properties" => media, "required" => Map.keys(media)}

    props =
      Map.merge(media, %{"created_at" => @date, "expires_at" => @date, "preview" => preview})

    %{"type" => "object", "properties" => props, "required" => Map.keys(props)}
  end

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp handle(action, args, auth) do
    {outcome, receipt} = Images.call(action, args, auth)
    assets = receipt["assets"] || []
    blocks = Enum.map(assets, &resource_link/1)

    preview =
      preview(assets, is_map(args) and Map.get(args, "include_preview", true) == true, auth)

    {:ok,
     %{
       "content" => [
         %{"type" => "text", "text" => receipt_text(action, receipt)} | blocks ++ preview
       ],
       "structuredContent" => receipt,
       "isError" => outcome == :error or receipt["status"] in ["failed", "unknown_outcome"]
     }}
  end

  defp resource_link(asset) do
    %{
      "type" => "resource_link",
      "name" => asset["asset_id"],
      "uri" => asset["uri"],
      "mimeType" => asset["mime_type"],
      "size" => asset["byte_size"]
    }
  end

  defp preview([asset | _], true, auth) do
    with {:ok, descriptor, bytes} <-
           Images.read(asset["asset_id"], :preview, auth, raw_budget("image.preview_max_bytes")) do
      [
        %{
          "type" => "image",
          "mimeType" => descriptor["mime_type"],
          "data" => Base.encode64(bytes)
        }
      ]
    else
      _unavailable -> []
    end
  end

  defp preview(_, _, _), do: []

  defp receipt_text(action, receipt) when action in [:generate, :edit] do
    receipt_text(receipt) <>
      " For an external reference, POST image bytes to this MCP endpoint's /images/assets path and use the returned asset_id."
  end

  defp receipt_text(_action, receipt), do: receipt_text(receipt)

  defp receipt_text(%{"assets" => [asset | _]} = receipt) do
    "Operation #{receipt["operation_id"]} is #{receipt["status"]}. Asset #{asset["asset_id"]} " <>
      "(#{asset["mime_type"]}, #{asset["width"]} × #{asset["height"]}, #{asset["byte_size"]} bytes): #{asset["uri"]}. " <>
      "Use its asset ID as target_asset_id with image::edit."
  end

  defp receipt_text(%{"error" => %{"code" => code}} = receipt) do
    operation =
      if receipt["operation_id"], do: "Operation #{receipt["operation_id"]}", else: "Request"

    recovery =
      case receipt["error"]["recovery"] do
        text when is_binary(text) ->
          text

        _ when code == "unknown_outcome" ->
          "Query this operation by ID. An upstream charge is possible."

        _ ->
          "Check the error and submission state before starting another operation."
      end

    "#{operation}: #{receipt["status"]} (#{code}). #{recovery}"
  end

  defp receipt_text(receipt) do
    "Operation #{receipt["operation_id"]} is #{receipt["status"]}. " <>
      "Use image::get_result with operation_id #{receipt["operation_id"]}."
  end

  def resource_templates(auth) do
    if match?({:ok, _}, Images.Policy.authorize(auth, :read_asset)) do
      for variant <- ~w(original preview) do
        %{
          "name" => "Image #{variant}",
          "uriTemplate" => "backplane-image://assets/{asset_id}/#{variant}"
        }
      end
    else
      []
    end
  end

  def read_resource("backplane-image://assets/" <> path = uri, auth) do
    with [id, variant] when variant in ~w(original preview) <- String.split(path, "/"),
         {:ok, ^id} <- Ecto.UUID.cast(id) do
      case Images.read(
             id,
             if(variant == "original", do: :original, else: :preview),
             auth,
             raw_budget("image.resource_max_bytes")
           ) do
        {:ok, descriptor, bytes} ->
          {:ok,
           %{
             "contents" => [
               %{
                 "uri" => uri,
                 "mimeType" => descriptor["mime_type"],
                 "blob" => Base.encode64(bytes)
               }
             ]
           }}

        {:error, :payload_too_large} ->
          path =
            Resources.path(auth.resource) <> "/images/assets/" <> id <> "?variant=" <> variant

          {:error, :image_resource, "payload_too_large: use authenticated GET #{path}"}

        {:error, reason} ->
          {:error, :image_resource, Atom.to_string(reason)}
      end
    else
      _ -> {:error, :image_resource, "asset_not_found"}
    end
  end

  def read_resource(_, _), do: {:error, :image_resource, "asset_not_found"}

  defp raw_budget(setting) do
    case Backplane.Settings.get(setting) do
      n when is_integer(n) and n > 0 -> div(min(n, @max_encoded_media_bytes), 4) * 3
      _ -> 0
    end
  end
end
