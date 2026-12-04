defmodule TeslaApi.AuthTest do
  use ExUnit.Case, async: false

  alias TeslaApi.{Auth, Config, Error}

  setup do
    config = Application.fetch_env!(:teslamate, Config)
    configure_region("na")
    on_exit(fn -> Application.put_env(:teslamate, Config, config) end)
  end

  defp configure_region(region) do
    env = %{"TESLA_FLEET_REGION" => region, "TESLA_FLEET_CLIENT_ID" => "fleet-client-id"}
    Application.put_env(:teslamate, Config, Config.load!(&Map.get(env, &1)))
  end

  defp auth(claims \\ %{}), do: %Auth{token: FleetJWT.build(claims), refresh_token: "refresh"}

  describe "validate_fleet_token/2" do
    test "合法的 Fleet 權杖通過，並帶出 scopes、audience 與 region" do
      assert {:ok, %Auth{} = validated} = Auth.validate_fleet_token(auth(), "na")

      assert validated.scopes == ["openid", "offline_access", "vehicle_device_data"]
      assert FleetJWT.na() in validated.audience
      assert validated.region == "na"
      assert validated.token == auth().token
    end

    test "預設以設定的區域比對 aud" do
      assert {:ok, %Auth{}} = Auth.validate_fleet_token(auth())

      configure_region("eu")
      assert {:error, %Error{reason: :incorrect_region}} = Auth.validate_fleet_token(auth())
    end

    test "scp 是以空白分隔的字串也可以" do
      auth = auth(%{"scp" => "openid offline_access vehicle_device_data"})

      assert {:ok, %Auth{scopes: ["openid", "offline_access", "vehicle_device_data"]}} =
               Auth.validate_fleet_token(auth, "na")
    end

    test "aud 是單一字串也可以" do
      assert {:ok, %Auth{audience: [aud]}} =
               Auth.validate_fleet_token(auth(%{"aud" => FleetJWT.eu()}), "eu")

      assert aud == FleetJWT.eu()
    end

    test "aud 同時列出兩個區域時，設定區域在其中即通過" do
      claims = %{"aud" => [FleetJWT.na(), FleetJWT.eu()]}

      assert {:ok, %Auth{}} = Auth.validate_fleet_token(auth(claims), "na")
      assert {:ok, %Auth{}} = Auth.validate_fleet_token(auth(claims), "eu")

      assert {:error, %Error{reason: :incorrect_region}} =
               Auth.validate_fleet_token(auth(claims), "cn")
    end

    test "跨區的 aud 被拒絕，訊息是穩定的代碼，不帶 claims 或某個語系的文字" do
      claims = %{"aud" => [FleetJWT.eu()], "ou_code" => "EU"}

      assert {:error, %Error{reason: :incorrect_region, message: "audience_mismatch"}} =
               Auth.validate_fleet_token(auth(claims), "na")
    end

    test "缺少 aud 被拒絕" do
      assert {:error, %Error{reason: :incorrect_region}} =
               Auth.validate_fleet_token(auth(%{"aud" => :drop}), "na")
    end

    test "Owners API 權杖（沒有 vehicle_device_data）被拒絕" do
      claims = %{
        "aud" => ["https://ownership.tesla.com/", FleetJWT.na()],
        "scp" => ["openid", "email", "offline_access"]
      }

      assert {:error, %Error{reason: :missing_required_scope, message: "missing_scope"}} =
               Auth.validate_fleet_token(auth(claims), "na")
    end

    test "沒有 scp 被視為缺少權限" do
      assert {:error, %Error{reason: :missing_required_scope}} =
               Auth.validate_fleet_token(auth(%{"scp" => :drop}), "na")
    end

    test "不是 JWT 的字串被拒絕" do
      for token <- ["", "not-a-jwt", "a.b", "a.b.c.d", "qts-" <> String.duplicate("x", 40)] do
        assert {:error, %Error{reason: :invalid_tokens}} =
                 Auth.validate_fleet_token(%Auth{token: token}, "na")
      end
    end

    test "沒有權杖被拒絕" do
      assert {:error, %Error{reason: :invalid_tokens}} =
               Auth.validate_fleet_token(%Auth{token: nil}, "na")
    end

    test "標頭或 payload 不是 JSON 物件被拒絕" do
      good = %{"alg" => "ES256"}

      for token <- [
            FleetJWT.assemble("not json", %{"scp" => ["vehicle_device_data"]}),
            FleetJWT.assemble(good, "not json"),
            FleetJWT.assemble(good, ~s(["vehicle_device_data"])),
            FleetJWT.assemble(~s("string"), %{"aud" => [FleetJWT.na()]}),
            "!!!." <> "e30" <> ".c2ln"
          ] do
        assert {:error, %Error{reason: :invalid_tokens}} =
                 Auth.validate_fleet_token(%Auth{token: token}, "na")
      end
    end

    test "接受 Base64URL 的 - 與 _ 字元" do
      # 0xFB 0xFF 0xBE 編成 "-_--"：只有 URL-safe 字母表能解開。
      payload = ~s({"aud":["#{FleetJWT.na()}"],"scp":"vehicle_device_data","x":"ûÿ¾?>>"})
      assert String.contains?(Base.url_encode64(payload, padding: false), ["-", "_"])

      token = FleetJWT.assemble(%{"alg" => "ES256"}, payload)

      assert {:ok, %Auth{}} = Auth.validate_fleet_token(%Auth{token: token}, "na")
    end

    test "錯誤內容不含權杖、refresh token 或其 payload" do
      secret = %Auth{
        token: FleetJWT.build(%{"sub" => "secret-subject"}),
        refresh_token: "secret-rt"
      }

      owners = %{
        secret
        | token: FleetJWT.build(%{"scp" => ["openid"], "sub" => "secret-subject"})
      }

      for {input, region} <- [
            {secret, "eu"},
            {owners, "na"},
            {%Auth{token: "secret-garbage", refresh_token: "secret-rt"}, "na"}
          ] do
        assert {:error, %Error{} = error} = Auth.validate_fleet_token(input, region)

        for text <- [inspect(error), Exception.message(error)] do
          refute text =~ "secret"
          refute text =~ input.token
        end
      end
    end
  end

  describe "fetch_client_id/0" do
    test "有設定時回傳 Client ID" do
      assert {:ok, "fleet-client-id"} = Auth.fetch_client_id()
    end

    test "沒有設定時回傳 :missing_client_id，訊息只是設定鍵" do
      Application.put_env(:teslamate, Config, Config.load!(fn _ -> nil end))

      assert {:error, %Error{reason: :missing_client_id, message: "TESLA_FLEET_CLIENT_ID"}} =
               Auth.fetch_client_id()
    end
  end

  describe "has_scope?/2" do
    test "依 JWT 的 scp 判斷，不需先帶出 scopes" do
      assert Auth.has_scope?(auth(), "vehicle_device_data")
      assert Auth.has_scope?(auth(), "offline_access")
      refute Auth.has_scope?(auth(), "vehicle_cmds")
    end

    test "scp 為字串時也可判斷" do
      assert Auth.has_scope?(auth(%{"scp" => "openid vehicle_cmds"}), "vehicle_cmds")
    end

    test "非 JWT 的權杖不具任何權限" do
      refute Auth.has_scope?(%Auth{token: "not-a-jwt"}, "vehicle_device_data")
      refute Auth.has_scope?(%Auth{token: nil}, "vehicle_device_data")
    end

    test "scope 完全相符才算，子字串不算" do
      refute Auth.has_scope?(
               auth(%{"scp" => ["vehicle_device_data_extra"]}),
               "vehicle_device_data"
             )
    end
  end

  describe "region 推導" do
    test "優先採用 ou_code" do
      claims = %{"aud" => [FleetJWT.na(), FleetJWT.eu()], "ou_code" => "EU"}

      assert {:ok, %Auth{region: "eu"}} = Auth.validate_fleet_token(auth(claims), "na")
    end

    test "沒有 ou_code 時由唯一的區域 aud 推導" do
      claims = %{"aud" => [FleetJWT.cn()], "ou_code" => :drop}

      assert {:ok, %Auth{region: "cn"}} = Auth.validate_fleet_token(auth(claims), "cn")
    end

    test "無法判定時留空，不猜測" do
      claims = %{"aud" => [FleetJWT.na(), FleetJWT.eu()], "ou_code" => :drop}

      assert {:ok, %Auth{region: nil}} = Auth.validate_fleet_token(auth(claims), "na")
    end
  end

  describe "region/1（供串流在 #12 改寫前沿用）" do
    test "中國區對應 :chinese，其餘為 :global" do
      assert Auth.region(%Auth{region: "cn"}) == :chinese
      assert Auth.region(%Auth{region: "na"}) == :global
      assert Auth.region(%Auth{region: "eu"}) == :global
    end

    test "Auth 沒有區域時採用設定的區域，絕不從權杖前綴推導" do
      assert Auth.region(%Auth{token: "cn-looks-like-owners-token"}) == :global

      configure_region("cn")
      assert Auth.region(%Auth{token: "qts-token"}) == :chinese
    end
  end
end
