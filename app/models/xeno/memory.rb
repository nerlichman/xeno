# frozen_string_literal: true

module Xeno
  # One saved record of a memory slot (see Xeno::MemorySlot). A slot, a scope key and a key
  # identify it; saving under the same three replaces the content.
  class Memory < ApplicationRecord
  end
end
