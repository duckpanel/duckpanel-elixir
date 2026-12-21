defmodule Duckpanel.StorageTest do
  use ExUnit.Case, async: true
  alias Duckpanel.Storage

  test "default client uses the SHA-256 hex digest of the project key" do
    assert Storage.path(name: Duckpanel, project_key: "abc", storage_directory: "state") ==
             "state/ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad.json"
  end

  test "named client hashes its name and project key separated by a null byte" do
    assert Storage.path(name: :secondary, project_key: "abc", storage_directory: "state") ==
             "state/d735ea45f6edfe8f68c2ce4f1d81e8c6bbcbb1e058aca692783a8b0666a45bf2.json"
  end
end
