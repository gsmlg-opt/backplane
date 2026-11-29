defmodule Backplane.LLM.Titles.PolicyTest do
  use ExUnit.Case, async: true

  alias Backplane.LLM.Titles.{Config, Policy}

  @generation_id "fe75dd29-66b0-45c0-a564-442e698eea7a"

  test "validates finite input and rejects caller execution controls" do
    config = %Config{}
    request = %{"input" => "修复会话标题", "generation_id" => @generation_id}
    assert {:ok, %{language: "auto", max_length: 60}} = Policy.validate_request(request, config)

    for field <- ~w(model provider tools stream background system prompt) do
      assert {:error, %{status: 400, code: "unknown_field"}} =
               Policy.validate_request(Map.put(request, field, true), config)
    end

    for input <- ["", "  \n", 123, <<255>>] do
      assert {:error, %{status: 400}} =
               Policy.validate_request(%{request | "input" => input}, config)
    end

    assert {:error, %{status: 413}} =
             Policy.validate_request(%{request | "input" => String.duplicate("a", 6_001)}, config)

    # Combining characters occupy one grapheme but still count against UTF-8 bytes.
    assert {:error, %{status: 413}} =
             Policy.validate_request(
               %{request | "input" => "a" <> String.duplicate("́", 13_000)},
               config
             )
  end

  test "validates language UUID and requested grapheme limits" do
    request = %{"input" => "title", "generation_id" => @generation_id}

    for {field, value} <- [
          {"language", "en\n"},
          {"language", "en-u"},
          {"language", "en-u-aa-u-bb"},
          {"language", <<255>>},
          {"language", String.duplicate("a", 65)},
          {"generation_id", "wrong"},
          {"max_length", 0},
          {"max_length", 61}
        ] do
      assert {:error, %{status: 400}} =
               Policy.validate_request(Map.put(request, field, value), %Config{})
    end

    assert {:ok, %{language: "x-private"}} =
             Policy.validate_request(Map.put(request, "language", "x-private"), %Config{})

    assert {:ok, %{language: "zh-Hant-TW", max_length: 4}} =
             Policy.validate_request(
               Map.merge(request, %{"language" => "zh-Hant-TW", "max_length" => 4}),
               %Config{}
             )
  end

  test "normalizes NFC and one outer quotation pair then truncates at grapheme boundaries" do
    assert {:ok, "é标题"} = Policy.normalize_title("  “é标题更长”  ", 3)
    assert {:ok, ~s("quoted")} = Policy.normalize_title(~s(""quoted""), 60)

    for value <- [
          "",
          "\"\"",
          "line\nexplanation",
          "line\rexplanation",
          "```code```",
          "bad\0title",
          nil,
          <<255>>
        ] do
      assert {:error, %{status: 502}} = Policy.normalize_title(value, 60)
    end
  end

  test "prompt replacement treats templates as literal text" do
    assert Policy.prompt("{{language}} {{max_length}} <%= dangerous() %>", %{
             language: "en",
             max_length: 10
           }) ==
             "en 10 <%= dangerous() %>"
  end
end
