require "../spec_helper"

# Counts the calls of `close`.
private class HttpClientWithCloseCount < HTTP::Client
  getter close_count = 0

  def close : Nil
    @close_count += 1
    super
  end
end

# Keeps the clients that it made.
private class HttpClientFactoryWithCloseCount < Awscr::S3::HttpClientFactory
  getter clients = [] of HttpClientWithCloseCount

  def acquire_raw_client(endpoint : URI) : HTTP::Client
    HttpClientWithCloseCount.new(endpoint).tap { |client| @clients << client }
  end
end

# Records the retry delays. It does not sleep.
private class HttpWithoutSleep < Awscr::S3::Http
  getter delays = [] of Time::Span

  private def sleep(span : Time::Span)
    @delays << span
  end
end

module Awscr::S3
  SIGNER = Awscr::Signer::Signers::V4.new("blah", "blah", "blah", "blah")

  ERROR_BODY = <<-BODY
    <?xml version="1.0" encoding="UTF-8"?>
    <Error>
      <Code>NoSuchKey</Code>
      <Message>The resource you requested does not exist</Message>
      <Resource>/mybucket/myfoto.jpg</Resource>
      <RequestId>4442587FB7D0A2F9</RequestId>
    </Error>
    BODY

  describe Http do
    describe "initialize" do
      it "sets the correct endpoint" do
        WebMock.stub(:get, "https://s3.amazonaws.com/")
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        http.get("/").status_code.should eq 200
      end

      it "sets the correct endpoint with a defined region" do
        WebMock.stub(:get, "https://s3-eu-west-1.amazonaws.com/")
          .to_return(status: 200)

        client = Client.new("eu-west-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        http.get("/").status_code.should eq 200
      end

      it "can set a custom endpoint" do
        WebMock.stub(:get, "https://nyc3.digitaloceanspaces.com")
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key", endpoint: "https://nyc3.digitaloceanspaces.com")

        http = Http.new(SIGNER, client.endpoint)

        http.get("/").status_code.should eq 200
      end

      it "can set a custom endpoint with a port" do
        WebMock.stub(:get, "http://127.0.0.1:9000")
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key", endpoint: "http://127.0.0.1:9000")

        http = Http.new(SIGNER, client.endpoint)

        http.get("/").status_code.should eq 200
      end
    end

    describe "client_factory" do
      it "calls `#acquire_client` and `#release` for each request" do
        factory = HttpClientFactoryMock.new
        http = Http.new(SIGNER, URI.parse("https://s3.amazonaws.com"), factory)

        WebMock.stub(:get, "https://s3.amazonaws.com/path").to_return(status: 200)

        http.get("/path")

        factory.acquired_count.should eq(1)
        factory.released_count.should eq(1)
      end
    end

    describe "get" do
      it "handles aws specific errors" do
        WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::NoSuchKey, "The resource you requested does not exist" do
          http.get("/sup")
        end
      end

      it "handles bad responses" do
        WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception do
          http.get("/sup")
        end
      end

      context "with body_io" do
        it "handles aws specific errors" do
          WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
            .to_return(status: 404, body: ERROR_BODY)

          client = Client.new("us-east-1", "some_access_key", "some_secret_key")

          http = Http.new(SIGNER, client.endpoint)

          expect_raises S3::NoSuchKey, "The resource you requested does not exist" do
            http.get("/sup")
          end
        end

        it "handles bad responses" do
          WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
            .to_return(status: 404)

          client = Client.new("us-east-1", "some_access_key", "some_secret_key")

          http = Http.new(SIGNER, client.endpoint)

          expect_raises S3::Exception do
            http.get("/sup")
          end
        end
      end
    end

    describe "error status" do
      it "is set on an error with an XML body" do
        WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        error = expect_raises(S3::NoSuchKey) { http.get("/sup") }
        error.status.should eq HTTP::Status::NOT_FOUND
      end

      it "is set on an error without a body, such as a HEAD of a missing object" do
        WebMock.stub(:head, "https://s3.amazonaws.com/missing?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        error = expect_raises(S3::Exception) { http.head("/missing") }
        error.status.should eq HTTP::Status::NOT_FOUND
      end

      it "is set on a streamed GET" do
        WebMock.stub(:get, "https://s3.amazonaws.com/sup?")
          .to_return(status: 503, body: <<-BODY)
            <?xml version="1.0" encoding="UTF-8"?>
            <Error><Code>SlowDown</Code><Message>Please reduce your request rate.</Message></Error>
            BODY

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        error = expect_raises(S3::SlowDown, "Please reduce your request rate.") do
          http.get("/sup") { |_| }
        end
        error.status.should eq HTTP::Status::SERVICE_UNAVAILABLE
      end

      it "is nil when the error didn't come from a response" do
        S3::Exception.new("Unknown signer version: v9").status.should be_nil
      end
    end

    describe "head" do
      it "handles aws specific errors" do
        WebMock.stub(:head, "https://s3.amazonaws.com/?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception, "The resource you requested does not exist" do
          http.head("/")
        end
      end

      it "handles bad responses" do
        WebMock.stub(:head, "https://s3.amazonaws.com/?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception do
          http.head("/")
        end
      end
    end

    describe "put" do
      it "handles aws specific errors" do
        WebMock.stub(:put, "https://s3.amazonaws.com/?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::NoSuchKey, "The resource you requested does not exist" do
          http.put("/", "")
        end
      end

      it "handles bad responses" do
        WebMock.stub(:put, "https://s3.amazonaws.com/?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception do
          http.put("/", "")
        end
      end

      it "sets the Content-Length header by default" do
        WebMock.stub(:put, "https://s3.amazonaws.com/document")
          .with(body: "abcd", headers: {"Content-Length" => "4"})
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)
        http.put("/document", "abcd")
      end

      it "passes additional headers, when provided" do
        WebMock.stub(:put, "https://s3.amazonaws.com/document")
          .with(body: "abcd", headers: {"Content-Length" => "4", "x-amz-meta-name" => "document"})
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)
        http.put("/document", "abcd", {"x-amz-meta-name" => "document"})
      end

      it "accepts explicit Content-Length header for streaming IO without #size" do
        WebMock.stub(:put, "https://s3.amazonaws.com/stream")
          .with(headers: {"Content-Length" => "100"})
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        r, w = IO.pipe
        w.write(Bytes.new(100, 65_u8))
        w.close

        resp = http.put("/stream", r, {"Content-Length" => "100"})
        resp.status_code.should eq(200)
      end

      it "sets X-Amz-Content-Sha256 to UNSIGNED-PAYLOAD for non-seekable streams" do
        WebMock.stub(:put, "https://s3.amazonaws.com/stream-unsigned")
          .with(headers: {"X-Amz-Content-Sha256" => "UNSIGNED-PAYLOAD", "Content-Length" => "5"})
          .to_return(status: 200)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")
        http = Http.new(SIGNER, client.endpoint)

        r, w = IO.pipe
        w.write("hello".to_slice)
        w.close

        resp = http.put("/stream-unsigned", r, {"Content-Length" => "5"})
        resp.status_code.should eq(200)
      end
    end

    describe "retries" do
      it "does not retry when retries is 0" do
        calls = 0
        WebMock.stub(:get, "https://s3.amazonaws.com/fail")
          .to_return do
            calls += 1
            raise IO::Error.new("connection reset")
          end

        client = Client.new("us-east-1", "key", "secret")
        http = Http.new(SIGNER, client.endpoint)

        expect_raises(IO::Error, "connection reset") do
          http.get("/fail", retries: 0)
        end
        calls.should eq(1)
      end

      it "rewinds rewindable body between retries" do
        calls = 0
        body = IO::Memory.new("test body")

        WebMock.stub(:put, "https://s3.amazonaws.com/retry")
          .to_return do
            calls += 1
            if calls == 1
              raise IO::Error.new("connection reset")
            else
              HTTP::Client::Response.new(200)
            end
          end

        client = Client.new("us-east-1", "key", "secret")
        http = Http.new(SIGNER, client.endpoint)

        resp = http.put("/retry", body, retries: 2)
        resp.status_code.should eq(200)
        calls.should eq(2)
      end

      it "raises clear error when retrying non-rewindable body" do
        calls = 0
        r, w = IO.pipe
        w.write(Bytes.new(10, 65_u8))
        w.close

        WebMock.stub(:put, "https://s3.amazonaws.com/stream-retry")
          .to_return do
            calls += 1
            raise IO::Error.new("connection reset")
          end

        client = Client.new("us-east-1", "key", "secret")
        http = Http.new(SIGNER, client.endpoint)

        expect_raises(S3::Exception, /Cannot retry request: body IO cannot be rewound/) do
          http.put("/stream-retry", r, {"Content-Length" => "10"}, retries: 2)
        end
        calls.should eq(1)
      end

      it "retries a streamed GET" do
        calls = 0
        WebMock.stub(:get, "https://s3.amazonaws.com/flaky")
          .to_return do
            calls += 1
            if calls == 1
              raise IO::Error.new("connection reset")
            else
              HTTP::Client::Response.new(200, body_io: IO::Memory.new("data"))
            end
          end

        client = Client.new("us-east-1", "key", "secret")
        http = Http.new(SIGNER, client.endpoint)

        body = http.get("/flaky", &.body_io.gets_to_end)
        body.should eq("data")
        calls.should eq(2)
      end

      it "closes the client after IO::EOFError" do
        WebMock.stub(:get, "https://s3.amazonaws.com/closed")
          .to_return { raise IO::EOFError.new }

        factory = HttpClientFactoryWithCloseCount.new
        http = Http.new(SIGNER, URI.parse("https://s3.amazonaws.com"), factory)

        expect_raises(IO::EOFError) { http.get("/closed", retries: 0) }
        expect_raises(IO::EOFError) { http.get("/closed", retries: 0) { |_| } }

        factory.clients.map(&.close_count).should eq([1, 1])
      end

      it "does not close the client after other IO errors" do
        WebMock.stub(:get, "https://s3.amazonaws.com/reset")
          .to_return { raise IO::Error.new("connection reset") }

        factory = HttpClientFactoryWithCloseCount.new
        http = Http.new(SIGNER, URI.parse("https://s3.amazonaws.com"), factory)

        expect_raises(IO::Error) { http.get("/reset", retries: 0) }
        expect_raises(IO::Error) { http.get("/reset", retries: 0) { |_| } }

        factory.clients.map(&.close_count).should eq([0, 0])
      end

      it "does the first retry without delay" do
        calls = 0
        WebMock.stub(:get, "https://s3.amazonaws.com/flaky")
          .to_return do
            calls += 1
            raise IO::Error.new("connection reset") if calls < 2
            HTTP::Client::Response.new(200)
          end

        client = Client.new("us-east-1", "key", "secret")
        http = HttpWithoutSleep.new(SIGNER, client.endpoint)

        http.get("/flaky").status_code.should eq(200)
        calls.should eq(2)
        http.delays.should be_empty
      end

      it "waits before the next retries, with a growing delay" do
        calls = 0
        WebMock.stub(:get, "https://s3.amazonaws.com/flaky")
          .to_return do
            calls += 1
            raise IO::Error.new("connection reset")
          end

        client = Client.new("us-east-1", "key", "secret")
        http = HttpWithoutSleep.new(SIGNER, client.endpoint, retry_delay: 100.milliseconds)

        expect_raises(IO::Error, "connection reset") do
          http.get("/flaky", retries: 8) { |_| }
        end
        calls.should eq(9)
        # The delay doubles, up to 32 times the base.
        http.delays.should eq([1, 2, 4, 8, 16, 32, 32].map { |factor| 100.milliseconds * factor })
      end

      it "does not wait after IO::EOFError (closed connections can be retried immediately)" do
        calls = 0
        WebMock.stub(:get, "https://s3.amazonaws.com/closed")
          .to_return do
            calls += 1
            raise IO::EOFError.new
          end

        client = Client.new("us-east-1", "key", "secret")
        http = HttpWithoutSleep.new(SIGNER, client.endpoint)

        expect_raises(IO::EOFError) { http.get("/closed", retries: 5) }
        calls.should eq(6)
        http.delays.should be_empty
      end
    end

    describe "post" do
      it "passes additional headers, when provided" do
        WebMock.stub(:post, "https://s3.amazonaws.com/?")
          .with(headers: {"x-amz-meta-name" => "document"})

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        Http.new(SIGNER, client.endpoint).post("/", headers: {"x-amz-meta-name" => "document"})
      end

      it "handles aws specific errors" do
        WebMock.stub(:post, "https://s3.amazonaws.com/?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::NoSuchKey, "The resource you requested does not exist" do
          http.post("/")
        end
      end

      it "handles bad responses" do
        WebMock.stub(:post, "https://s3.amazonaws.com/?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception do
          http.post("/")
        end
      end
    end

    describe "delete" do
      it "passes additional headers, when provided" do
        WebMock.stub(:delete, "https://s3.amazonaws.com/?")
          .with(headers: {"x-amz-mfa" => "123456"})

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        Http.new(SIGNER, client.endpoint).delete("/", headers: {"x-amz-mfa" => "123456"})
      end

      it "handles aws specific errors" do
        WebMock.stub(:delete, "https://s3.amazonaws.com/?")
          .to_return(status: 404, body: ERROR_BODY)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::NoSuchKey, "The resource you requested does not exist" do
          http.delete("/")
        end
      end

      it "handles bad responses" do
        WebMock.stub(:delete, "https://s3.amazonaws.com/?")
          .to_return(status: 404)

        client = Client.new("us-east-1", "some_access_key", "some_secret_key")

        http = Http.new(SIGNER, client.endpoint)

        expect_raises S3::Exception do
          http.delete("/")
        end
      end
    end
  end
end
