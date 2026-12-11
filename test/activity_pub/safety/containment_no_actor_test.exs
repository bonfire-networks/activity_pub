defmodule ActivityPub.Safety.ContainmentNoActorTest do
  @moduledoc """
  An object whose owner can't be found has no origin to be held to, so it is not contained: the check says no rather than raising, so a fetch of such an object fails as uncontained instead of crashing its caller.
  """
  use ActivityPub.DataCase

  alias ActivityPub.Safety.Containment

  @id "https://a.local/n/1"

  test "control: a Note attributed to someone on the same host is contained" do
    assert Containment.contain_origin(@id, %{
             "type" => "Note",
             "attributedTo" => "https://a.local/u"
           })
  end

  test "a Note attributed to an actor with no id is not contained" do
    refute Containment.contain_origin(@id, %{
             "type" => "Note",
             "attributedTo" => %{"type" => "Person"}
           })
  end

  test "a Note whose actor has no id is not contained" do
    refute Containment.contain_origin(@id, %{
             "type" => "Note",
             "actor" => %{"type" => "Person"}
           })
  end
end
