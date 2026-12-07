defmodule Backplane.Repo.Migrations.AddOpenAILiveService do
  use Ecto.Migration

  def up do
    replace_checks("'realtime', 'live'")
  end

  def down do
    replace_checks("'realtime'")
  end

  defp replace_checks(session_kinds) do
    drop constraint(:llm_openai_services, :llm_openai_services_kind_check)

    create constraint(:llm_openai_services, :llm_openai_services_kind_check,
             check:
               "kind IN ('decisions', 'images', 'embeddings', 'speech', 'transcription', #{session_kinds})"
           )

    for {name, column} <- [
          llm_openai_services_realtime_input_budget_check: :realtime_max_input_bytes,
          llm_openai_services_realtime_output_budget_check: :realtime_max_output_bytes
        ] do
      drop constraint(:llm_openai_services, name)

      create constraint(:llm_openai_services, name,
               check:
                 "kind NOT IN (#{session_kinds}) OR (#{column} IS NOT NULL AND #{column} > 0)"
             )
    end
  end
end
