defmodule Backplane.HostProtocol.Limits do
  @moduledoc "Shared ETF V1 wire and decoder budgets."

  def max_message_bytes, do: 640 * 1024
  def max_ref_bytes, do: 128
  def max_topic_bytes, do: 512
  def max_event_bytes, do: 128
  def max_depth, do: 64
  def max_nodes, do: 100_000
  def decode_heap_words, do: 2_000_000
  def decode_timeout_ms, do: 1_000
end
