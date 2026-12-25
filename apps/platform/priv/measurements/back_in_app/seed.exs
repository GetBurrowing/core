# Dev-only seed for task 01a2ab9f ("Back in the app faster"), stage 1.
#
#     podman exec dev-platform-<wt> mix run priv/measurements/back_in_app/seed.exs
#
# Run priv/measurements/ui_sluggishness/seed.exs first (tasks, people, three
# channels). This adds what a page load of chat has to carry on a busy
# install: many spaces in the sidebar and one space with a long history.
#
#   * 80 channels `wake-ch-01` .. `wake-ch-80`, the dev user and five others
#     in each, 30 messages each (2,400 messages);
#   * channel `wake-long-history`: 5,000 top-level messages.
#   (WAKE_SPACES, WAKE_MESSAGES and WAKE_LONG raise these, see below.)
#
# Every row is INVENTED. Nothing is read or copied from any install. The
# sizes are an assumption about a busy team install, not a measurement of
# one; they are printed at the end so a result can state them.
#
# Idempotent: a channel that already has its messages is left alone.

{guard, _} = Code.eval_file("../ui_sluggishness/guard.exs", __DIR__)
:ok = guard.({Mix.env(), System.get_env("MIX_ENV")})

import Ecto.Query

Logger.configure(level: :warning)

alias Platform.Repo
alias Platform.Accounts
alias Platform.Chat

{:ok, dev_user} =
  Accounts.find_or_create_from_oidc(%{
    sub: "dev-local-user",
    email: "dev@localhost",
    name: "Dev User"
  })

others =
  for {slug, name} <- [
        {"perf-ada", "Ada Okafor"},
        {"perf-bo", "Bo Lindqvist"},
        {"perf-cy", "Cyra Patel"},
        {"perf-dm", "Dmitri Hale"},
        {"perf-eve", "Eve Moreau"}
      ] do
    {:ok, u} =
      Accounts.find_or_create_from_oidc(%{
        sub: "dev-#{slug}",
        email: "#{slug}@localhost",
        name: name
      })

    u
  end

people = [dev_user | others]

root_org =
  Platform.Tenancy.get_root_org() || raise "no root org in the dev DB; boot the dev server once"

lines = [
  "Pushed the branch, the rig is green.",
  "Can someone look at the board column widths on a phone?",
  "The export finished; 1,204 rows, two skipped.",
  "I moved the meeting to Thursday.",
  "That matches what I saw yesterday. The second retry is the slow one.",
  "Notes are in the canvas above. Three open questions at the bottom.",
  "Agreed. Let's keep the old ids so the hooks still resolve.",
  "Longer note: the first pass found nothing, the second pass found the cause in the " <>
    "sort order, and the third pass was only to make sure the fix did not move the " <>
    "scroll position. All three runs are in the log with their times."
]

ensure = fn slug, name, count ->
  space =
    case Chat.get_space_by_slug(slug) do
      nil ->
        {:ok, s} =
          Chat.create_space(%{
            name: name,
            slug: slug,
            kind: "channel",
            org_id: root_org.id,
            created_by: dev_user.id,
            description: "back_in_app measurement seed"
          })

        s

      s ->
        s
    end

  participants =
    for u <- people do
      case Repo.get_by(Platform.Chat.Participant,
             space_id: space.id,
             participant_type: "user",
             participant_id: u.id
           ) do
        nil ->
          {:ok, p} =
            Chat.add_participant(space.id, %{
              participant_type: "user",
              participant_id: u.id,
              display_name: u.name,
              joined_at: DateTime.add(DateTime.utc_now(), -14, :day)
            })

          p

        p ->
          p
      end
    end

  have = Repo.aggregate(from(m in Platform.Chat.Message, where: m.space_id == ^space.id), :count)

  if have < count do
    for i <- (have + 1)..count do
      p = Enum.at(participants, rem(i, length(participants)))

      {:ok, _} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: p.id,
          content_type: "text",
          content: "#{i}. #{Enum.at(lines, rem(i, length(lines)))}"
        })
    end
  end

  space
end

# Sizes can be raised for a second, larger measurement:
#   WAKE_SPACES=250 WAKE_MESSAGES=40 WAKE_LONG=5000 mix run .../seed.exs
env_int = fn name, default ->
  case System.get_env(name) do
    nil -> default
    value -> String.to_integer(value)
  end
end

spaces = env_int.("WAKE_SPACES", 80)
per_space = env_int.("WAKE_MESSAGES", 30)

for n <- 1..spaces do
  nn = String.pad_leading(Integer.to_string(n), 2, "0")
  ensure.("wake-ch-#{nn}", "Wake channel #{nn}", per_space)
end

ensure.("wake-long-history", "Wake long history", env_int.("WAKE_LONG", 5_000))

# Task 01a2abe6 stage 1: WAKE_BULK=1 goes on to a much larger install
# (about 2,000 spaces and 830,000 messages, inserted in batches). See bulk.exs.
if System.get_env("WAKE_BULK") == "1", do: Code.eval_file("bulk.exs", __DIR__)

count = fn schema -> Repo.aggregate(schema, :count) end

IO.puts(
  "back_in_app seed: spaces=#{count.(Platform.Chat.Space)} " <>
    "messages=#{count.(Platform.Chat.Message)} " <>
    "participants=#{count.(Platform.Chat.Participant)} " <>
    "tasks=#{count.(Platform.Tasks.Task)} users=#{count.(Platform.Accounts.User)}"
)
