class CreateXenoMemories < ActiveRecord::Migration[8.1]
  # One row per saved record of a memory slot. A record is addressed by its slot, the key of the
  # scope that owns it (a session, a person, or the agent), and its own key; saving under an
  # existing key replaces the content.
  def change
    create_table :xeno_memories do |t|
      t.string :slot, null: false
      t.string :scope_key, null: false
      t.string :key, null: false
      t.text :content, null: false
      t.timestamps
    end

    add_index :xeno_memories, %i[slot scope_key key], unique: true
  end
end
