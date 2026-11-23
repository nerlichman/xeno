class UpgradeRubyLlmTablesTo22 < ActiveRecord::Migration[8.1]
  # Baked, not read from RubyLLM::Accounting::Usage::Entry::OPERATIONS: a migration has to
  # describe the schema at the moment it ran, whatever the constant grows into.
  RECORDED_OPERATIONS = %w[
    chat embedding moderation image speech transcription ocr rerank judgment video research code_execution
  ].freeze

  # Brings the RubyLLM tables to the shape ruby_llm 2.2 reads and writes. Every step is guarded,
  # so it also applies cleanly to tables RubyLLM's own installer created.
  def up
    add_column :ruby_llm_models, :unlisted_at, :datetime, if_not_exists: true
    jsonb_registry_columns if connection.adapter_name == "PostgreSQL"

    add_column :ruby_llm_tool_calls, :provider_call_id, :string, if_not_exists: true
    add_column :ruby_llm_tool_calls, :namespace, :string, if_not_exists: true
    add_column :ruby_llm_tool_calls, :remote, :boolean, null: false, default: false, if_not_exists: true
    add_column :ruby_llm_tool_calls, :claimed_until, :datetime, if_not_exists: true
    add_column :ruby_llm_tool_calls, :mcp_state, :json, if_not_exists: true
    add_column :ruby_llm_tool_calls, :mcp_result, :json, if_not_exists: true

    upgrade_usages
    upgrade_batches

    add_column :xeno_messages, :cache_ttl, :string, if_not_exists: true
    add_column :xeno_messages, :phase, :string, if_not_exists: true

    create_queued_messages
    create_chat_files
    create_mcp_credentials
    create_provider_files
  end

  # Any of these columns and tables may have existed before this ran, so rolling back leaves the
  # schema as it is.
  def down
  end

  private

  # RubyLLM bulk-upserts the model registry, and the upsert compares every column to decide
  # whether a row changed: Postgres can compare jsonb, but not json.
  def jsonb_registry_columns
    %i[modalities capabilities pricing metadata].each do |column|
      next unless column_exists?(:ruby_llm_models, column, :json)

      change_column :ruby_llm_models, column, :jsonb, using: "#{column}::jsonb"
    end
  end

  def upgrade_usages
    add_reference :ruby_llm_usages, :owner, polymorphic: true, index: true, if_not_exists: true
    add_column :ruby_llm_usages, :characters, :integer, if_not_exists: true
    add_column :ruby_llm_usages, :audio_seconds, :decimal, precision: 16, scale: 6, if_not_exists: true
    add_column :ruby_llm_usages, :search_units, :integer, if_not_exists: true
    add_column :ruby_llm_usages, :server_tool_use, :json, if_not_exists: true
    %i[characters_cost audio_seconds_cost search_units_cost].each do |column|
      add_column :ruby_llm_usages, column, :decimal, precision: 16, scale: 10, if_not_exists: true
    end
    %i[workflow_id workflow_name workflow_step_id workflow_step_name].each do |column|
      add_column :ruby_llm_usages, column, :string, if_not_exists: true
    end
    add_index :ruby_llm_usages, :workflow_id, if_not_exists: true

    widen_operation_constraint
  end

  # By union, never narrowing: every operation the table already accepts stays accepted. A check
  # with other conditions is the host app's own and stays as it is.
  def widen_operation_constraint
    lists = check_constraints(:ruby_llm_usages).select { |check| operation_list?(check.expression) }
    current = lists.map { |check| check.expression.scan(/'(\w+)'/).flatten }
    return if current.all? { |names| (RECORDED_OPERATIONS - names).empty? }

    lists.each { |check| remove_check_constraint :ruby_llm_usages, check.expression, name: check.name }
    operations = current.flatten.union(RECORDED_OPERATIONS).map { |operation| connection.quote(operation) }
    add_check_constraint :ruby_llm_usages, "operation IN (#{operations.join(', ')})"
  end

  # A plain allow-list on the column, however the database prints it back:
  # `operation IN ('chat', …)` or `((operation)::text = ANY (ARRAY['chat'::character varying, …]))`.
  def operation_list?(expression)
    expression.match?(/\A\(*[`"]?operation[`"]?\)*(?:::\w+)?\s*(?:in\b|=\s*any\b)/i) &&
      !expression.match?(/\b(?:and|or|not)\b|<>|!=/i)
  end

  def upgrade_batches
    add_column :ruby_llm_batches, :raw_status, :string, if_not_exists: true
    add_column :ruby_llm_batches, :reported_cost, :json, if_not_exists: true

    # Rows an older RubyLLM left without a status keep the column nullable.
    if column_exists?(:ruby_llm_batches, :status, null: true) &&
       select_value("SELECT 1 FROM ruby_llm_batches WHERE status IS NULL").nil?
      change_column_null :ruby_llm_batches, :status, false
    end
  end

  def create_queued_messages
    create_table :ruby_llm_queued_messages, if_not_exists: true do |t|
      t.references :chat, polymorphic: true, null: false, index: false
      t.references :sender, polymorphic: true, index: false
      t.text :content
      t.boolean :steer, default: true, null: false
      t.timestamps

      t.index [ :chat_type, :chat_id ]
      t.index [ :sender_type, :sender_id ]
    end
  end

  def create_chat_files
    create_table :ruby_llm_chat_files, if_not_exists: true do |t|
      t.references :chat, polymorphic: true, null: false, index: false
      t.references :owner, polymorphic: true, index: false
      t.string :path, null: false
      t.string :content_type
      t.bigint :byte_size
      t.string :digest
      t.text :text
      t.string :read_digest
      t.timestamps

      t.index [ :chat_type, :chat_id, :path ]
      t.index [ :owner_type, :owner_id ]
    end
  end

  def create_mcp_credentials
    create_table :ruby_llm_mcp_credentials, if_not_exists: true do |t|
      t.references :owner, polymorphic: true
      t.string :key, null: false
      t.text :data
      t.timestamps

      t.index :key, unique: true
    end
  end

  def create_provider_files
    create_table :ruby_llm_provider_files, if_not_exists: true do |t|
      t.string :blob_key, null: false
      t.string :provider, null: false
      t.string :account, null: false
      t.text :file_id, null: false
      t.datetime :expires_at
      t.timestamps

      t.index [ :blob_key, :provider, :account ], unique: true, name: "index_ruby_llm_provider_files_uniqueness"
    end
  end
end
