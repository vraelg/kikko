require "test_helper"

class NoteTest < ActiveSupport::TestCase
  test "requires a title" do
    note = Note.new(body: "Body without title")
    assert_not note.valid?
    assert_includes note.errors[:title], "can't be blank"
  end

  test "saves a valid note" do
    note = Note.new(title: "Kikko Rails 8", body: "SQLite3 + Hotwire starter")
    assert note.valid?
    assert note.save
  end
end
