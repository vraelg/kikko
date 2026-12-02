require "test_helper"

class NotesControllerTest < ActionDispatch::IntegrationTest
  test "GET / renders notes index" do
    get root_url
    assert_response :success
  end

  test "GET /healthz returns ok" do
    get "/healthz"
    assert_response :success
    assert_equal "ok", response.body
  end

  test "POST /notes creates a note and DELETE /notes/:id removes it" do
    assert_difference("Note.count", 1) do
      post notes_url, params: { note: { title: "Ship it", body: "Rails 8 + Hotwire" } }
    end
    assert_redirected_to notes_url

    note = Note.last
    assert_difference("Note.count", -1) do
      delete note_url(note)
    end
    assert_redirected_to notes_url
  end
end
