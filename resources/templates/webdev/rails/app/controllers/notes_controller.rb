class NotesController < ApplicationController
  def index
    @notes = Note.recent
    @note = Note.new
  end

  def create
    @note = Note.new(note_params)

    if @note.save
      respond_to do |format|
        format.turbo_stream
        format.html { redirect_to notes_path, notice: "Note created." }
      end
    else
      @notes = Note.recent
      render :index, status: :unprocessable_entity
    end
  end

  def destroy
    @note = Note.find(params[:id])
    @note.destroy!

    respond_to do |format|
      format.turbo_stream
      format.html { redirect_to notes_path, notice: "Note deleted." }
    end
  end

  private

  def note_params
    params.require(:note).permit(:title, :body)
  end
end
