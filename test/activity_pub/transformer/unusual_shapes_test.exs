defmodule ActivityPub.Federator.Transformer.UnusualShapesTest do
  @moduledoc "Valid ActivityStreams shapes that few implementations send: a bare string or a `Link` where an object is usual, or one value where a list is."
  use ActivityPub.DataCase, async: true

  alias ActivityPub.Federator.Transformer

  @actor "https://a.example/users/a"
  @file_url "https://a.example/f.jpg"
  @b "https://b.example/users/b"
  @c "https://c.example/users/c"

  defp fixed(extra) do
    %{"id" => "https://a.example/objects/1", "type" => "Note", "attributedTo" => @actor}
    |> Map.merge(extra)
    |> Transformer.fix_object()
  end

  describe "attachment" do
    test "a plain string in a list becomes a document" do
      assert %{
               "attachment" => [
                 %{
                   "type" => "Document",
                   "url" => [%{"href" => @file_url, "type" => "Link"}]
                 }
               ]
             } = fixed(%{"attachment" => [@file_url]})
    end

    test "a plain string with no list becomes a document in a list" do
      assert %{
               "attachment" => [
                 %{
                   "type" => "Document",
                   "url" => [%{"href" => @file_url, "type" => "Link"}]
                 }
               ]
             } = fixed(%{"attachment" => @file_url})
    end

    test "is kept when its `url` is a list that starts with a string" do
      attachment = %{
        "type" => "Image",
        "url" => [@file_url, %{"type" => "Link", "href" => "https://a.example/small.jpg"}]
      }

      assert %{"attachment" => [%{"type" => "Image", "url" => [%{"href" => @file_url}]}]} =
               fixed(%{"attachment" => [attachment]})
    end

    test "with only an `id` is kept, with that as its address" do
      article = %{"type" => "Article", "id" => "https://a.example/articles/1"}

      assert %{
               "attachment" => [
                 %{"type" => "Article", "url" => [%{"href" => "https://a.example/articles/1"}]}
               ]
             } = fixed(%{"attachment" => article})
    end

    test "control: an object with a string `url` comes out as it did" do
      assert %{"attachment" => [%{"type" => "Image", "url" => [%{"href" => @file_url}]}]} =
               fixed(%{"attachment" => [%{"type" => "Image", "url" => @file_url}]})
    end
  end

  test "a document with several types and no id gets one named after the first" do
    assert ActivityPub.Utils.derived_id(@actor, %{"type" => ["Arrive", "Activity"]}) =~
             "#{@actor}#arrive-"
  end

  describe "an emoji with no name" do
    @icon %{"type" => "Image", "url" => "https://a.example/emoji.png"}

    test "is left out, and a named one beside it is kept" do
      named = %{"type" => "Emoji", "name" => ":cat:", "icon" => @icon}

      assert %{"emoji" => %{"cat" => "https://a.example/emoji.png"} = emoji} =
               fixed(%{"tag" => [%{"type" => "Emoji", "icon" => @icon}, named]})

      assert map_size(emoji) == 1
    end

    test "is left out when it is the only tag" do
      assert %{"emoji" => emoji} = fixed(%{"tag" => %{"type" => "Emoji", "icon" => @icon}})
      assert emoji == %{}
    end
  end

  describe "addressing" do
    for field <- ["to", "cc"] do
      test "`#{field}` as one embedded object becomes a list of its id" do
        assert %{unquote(field) => [@b]} =
                 fixed(%{unquote(field) => %{"type" => "Group", "id" => @b}})
      end

      test "`#{field}` as one Link becomes a list of its href" do
        assert %{unquote(field) => [@b]} =
                 fixed(%{unquote(field) => %{"type" => "Link", "href" => @b}})
      end

      test "`#{field}` as a mixed list keeps every entry, in the order sent" do
        assert %{unquote(field) => [@b, @c, @actor]} =
                 fixed(%{
                   unquote(field) => [
                     %{"type" => "Person", "id" => @b},
                     @c,
                     %{"type" => "Link", "href" => @actor}
                   ]
                 })
      end

      test "control: `#{field}` as a string or a list of strings comes out as it did" do
        assert %{unquote(field) => [@b]} = fixed(%{unquote(field) => @b})
        assert %{unquote(field) => [@b, @c]} = fixed(%{unquote(field) => [@b, @c]})
      end
    end

    test "control: the short form of Public still becomes the full URI" do
      public = ActivityPub.Config.public_uri()
      assert %{"to" => [^public]} = fixed(%{"to" => "as:Public"})
    end
  end
end
