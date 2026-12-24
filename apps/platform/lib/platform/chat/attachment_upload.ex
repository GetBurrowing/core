defmodule Platform.Chat.AttachmentUpload do
  @moduledoc """
  An agent's latest upload of bytes that a space already had (task 01a2a5fc).
  Such an upload is answered with the earlier `Platform.Chat.Attachment`, so
  that row says nothing about it. A first upload has no row here: its uploader
  and time are on the attachment. Read and written through `Platform.Chat`.
  """

  use Ecto.Schema

  @primary_key false

  schema "chat_attachment_uploads" do
    field(:attachment_id, :binary_id, primary_key: true)
    field(:agent_id, :binary_id, primary_key: true)
    field(:uploaded_at, :utc_datetime_usec)
  end
end
