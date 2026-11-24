class AddTurnToXenoPendingMessages < ActiveRecord::Migration[8.1]
  # A queued message bound to a turn has joined it and waits for that turn's next model call.
  def change
    add_reference :xeno_pending_messages, :turn, foreign_key: { to_table: :xeno_turns, on_delete: :nullify }
  end
end
