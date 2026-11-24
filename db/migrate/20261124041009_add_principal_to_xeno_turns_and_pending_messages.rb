class AddPrincipalToXenoTurnsAndPendingMessages < ActiveRecord::Migration[8.1]
  # A queued message records who sent it, and a turn runs as the sender of the message that
  # started it. Rows written before ran as their session's principal, so they get it.
  def up
    add_column :xeno_turns, :principal, :json, if_not_exists: true
    add_column :xeno_pending_messages, :principal, :json, if_not_exists: true

    %w[xeno_turns xeno_pending_messages].each do |table|
      execute <<~SQL
        UPDATE #{table} SET principal = (
          SELECT xeno_sessions.principal FROM xeno_sessions WHERE xeno_sessions.id = #{table}.session_id
        ) WHERE principal IS NULL
      SQL
    end
  end

  def down
    remove_column :xeno_pending_messages, :principal, if_exists: true
    remove_column :xeno_turns, :principal, if_exists: true
  end
end
