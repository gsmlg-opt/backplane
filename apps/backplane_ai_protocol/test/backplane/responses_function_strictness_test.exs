defmodule Backplane.AiProtocol.ResponsesFunctionStrictnessTest do
  use ExUnit.Case, async: true

  alias Backplane.AiProtocol.{Codec, Error, Request, Serialization, ToolDefinition}
  alias Backplane.AiProtocol.Codec.OpenAIResponses

  @optional_schema %{
    "type" => "object",
    "properties" => %{
      "query" => %{"type" => "string"},
      "limit" => %{"type" => "integer"},
      "source_id" => %{"type" => "string"},
      "cursor" => %{"type" => "string"}
    },
    "required" => ["query"],
    "additionalProperties" => false
  }
  @required_schema %{
    "type" => "object",
    "properties" => %{"query" => %{"type" => "string"}},
    "required" => ["query"],
    "additionalProperties" => false
  }

  test "ordinary functions preserve optional arguments with explicit non-strict wire semantics" do
    request = request("search", @optional_schema)
    assert {:ok, %{"tools" => [declaration]}} = Codec.encode_request(:openai_responses, request)
    assert declaration["strict"] == false
    assert declaration["parameters"] == @optional_schema
    assert hd(request.tools).input_schema == @optional_schema
  end

  test "portable atom-keyed schemas preserve optional fields after wire normalization" do
    schema = %{
      type: "object",
      properties: %{query: %{type: "string"}, cursor: %{type: "string"}},
      required: ["query"],
      additionalProperties: false
    }

    assert {:ok, %{"tools" => [%{"strict" => false, "parameters" => parameters}]}} =
             Codec.encode_request(:openai_responses, request("search", schema))

    assert parameters["required"] == ["query"]
    assert Map.keys(parameters["properties"]) |> Enum.sort() == ["cursor", "query"]
  end

  test "namespace members retain optional arguments and their original schemas" do
    assert {:ok, %{"tools" => [namespace]}} =
             Codec.encode_request(:openai_responses, request("skills::search", @optional_schema))

    assert %{"type" => "namespace", "name" => "skills", "tools" => [declaration]} = namespace
    assert declaration["name"] == "search"
    assert declaration["strict"] == false
    assert declaration["parameters"] == @optional_schema
    refute Map.has_key?(namespace, "strict")
  end

  test "nested objects, array items, alternatives and referenced definitions retain optional fields" do
    schemas = [
      object("filter", @optional_schema),
      object("filters", %{"type" => "array", "items" => @optional_schema}),
      object("filter", %{"anyOf" => [@optional_schema, %{"type" => "null"}]}),
      object("filter", %{"allOf" => [@optional_schema]}),
      object("filter", %{"$ref" => "#/$defs/filter"})
      |> Map.put("$defs", %{"filter" => @optional_schema})
    ]

    for schema <- schemas do
      assert {:ok, %{"tools" => [%{"strict" => false, "parameters" => ^schema}]}} =
               Codec.encode_request(:openai_responses, request("search", schema))
    end
  end

  test "required declarations keep existing strict-default behavior and ignore schema-shaped annotations" do
    annotations = %{
      "default" => @optional_schema,
      "examples" => [@optional_schema],
      "enum" => [@optional_schema],
      "const" => @optional_schema,
      "x-metadata" => @optional_schema
    }

    for schema <- [
          @required_schema,
          object("filter", @required_schema),
          Map.merge(@required_schema, annotations)
        ] do
      assert {:ok, %{"tools" => [declaration]}} =
               Codec.encode_request(:openai_responses, request("search", schema))

      refute Map.has_key?(declaration, "strict")
      assert declaration["parameters"] == schema
    end
  end

  test "explicit strict modes override schema inference for ordinary and namespaced functions" do
    for strict <- [true, false],
        name <- ["search", "skills::search"],
        schema <- [@optional_schema, @required_schema] do
      assert {:ok, %{"tools" => [outer]}} =
               Codec.encode_request(:openai_responses, request(name, schema, strict: strict))

      declaration = if outer["type"] == "namespace", do: hd(outer["tools"]), else: outer
      assert declaration["strict"] == strict
      assert declaration["parameters"] == schema
    end
  end

  test "an explicit strict declaration overrides the Codex archive default" do
    request = request("history::search_contents", @optional_schema, strict: true)
    assert {:ok, opts} = OpenAIResponses.codex_tool_options(request)

    assert {:ok, %{"tools" => [%{"tools" => [declaration]}]}} =
             Codec.encode_request(:openai_responses, request, opts)

    assert declaration["strict"] == true
  end

  test "strict modes survive typed validation and portable JSON round trips" do
    for strict <- [true, false] do
      assert {:ok, tool} =
               ToolDefinition.new(%{
                 name: "search",
                 input_schema: @optional_schema,
                 strict: strict
               })

      assert tool.strict == strict
      assert {:ok, ^tool} = ToolDefinition.new(tool)
      assert {:ok, json} = Serialization.to_json(tool)
      assert {:ok, decoded} = Serialization.from_json(json)
      assert decoded["strict"] == strict

      assert {:ok, restored} =
               ToolDefinition.new(%{
                 name: decoded["name"],
                 input_schema: decoded["input_schema"],
                 strict: decoded["strict"]
               })

      assert restored == tool
      assert {:ok, request} = Request.new(%{model: "m", input: [], tools: [restored]})
      assert hd(request.tools).strict == strict
    end
  end

  test "string strict keys retain boolean values and conflicting aliases fail validation" do
    attrs = %{"strict" => true, :name => "search", :input_schema => @optional_schema}
    assert {:ok, tool} = ToolDefinition.new(attrs)
    assert tool.strict == true

    assert {:error, %Error{kind: :invalid_request}} =
             ToolDefinition.new(Map.put(attrs, :strict, false))
  end

  test "omitted strict fields stay absent in portable declarations" do
    assert {:ok, tool} = ToolDefinition.new(%{name: "search", input_schema: @required_schema})
    assert tool.strict == nil
    assert {:ok, json} = Serialization.to_json(tool)
    assert {:ok, decoded} = Serialization.from_json(json)
    refute Map.has_key?(decoded, "strict")
  end

  test "invalid strict values and custom strict declarations are rejected" do
    for strict <- ["true", 1, %{}, []] do
      assert {:error, %Error{kind: :invalid_request}} =
               ToolDefinition.new(%{
                 name: "search",
                 input_schema: @required_schema,
                 strict: strict
               })
    end

    assert {:error, %Error{kind: :invalid_request}} =
             ToolDefinition.new(%{name: "apply_patch", input_kind: :custom, strict: true})
  end

  test "custom tools keep their format and omit function strictness" do
    assert {:ok, request} =
             Request.new(%{
               model: "m",
               input: [],
               tools: [
                 %{name: "apply_patch", input_kind: :custom, format: %{"type" => "text"}}
               ]
             })

    assert {:ok, %{"tools" => [declaration]}} = Codec.encode_request(:openai_responses, request)

    assert declaration == %{
             "type" => "custom",
             "name" => "apply_patch",
             "format" => %{"type" => "text"}
           }
  end

  defp object(name, schema) do
    %{
      "type" => "object",
      "properties" => %{name => schema},
      "required" => [name],
      "additionalProperties" => false
    }
  end

  defp request(name, schema, attrs \\ []) do
    {:ok, request} =
      Request.new(%{
        model: "m",
        input: [],
        tools: [Map.merge(%{name: name, input_schema: schema}, Map.new(attrs))]
      })

    request
  end
end
