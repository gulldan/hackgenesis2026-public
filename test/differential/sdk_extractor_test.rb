# frozen_string_literal: true

# The differential report reads vendor SDKs with regular expressions over Ruby
# source. That is the only fragile part of it, and it fails silently: a
# generator template that moves a line turns every row into "the SDK exposes no
# such operation" rather than into an error.
#
# These fixtures are hand-cut excerpts of the two SDK layouts, small enough to
# read and shaped exactly like the real files. If a vendor changes the shape,
# the report goes quiet and this test stays green — that is the point of
# keeping it: it pins what the parser understands, so a quiet report can be
# diagnosed by running one test instead of re-reading 20k lines of SDK.

require "minitest/autorun"
require "tmpdir"
require "fileutils"

require_relative "../../script/sdk_differential"

class SdkExtractorTest < Minitest::Test
  def test_the_adyen_extractor_reads_verb_path_summary_base_url_and_credentials
    Dir.mktmpdir do |root|
      write(root, "lib/adyen/services/payout.rb", <<~RUBY)
        module Adyen
          class Payout
            DEFAULT_VERSION = 68
            def initialize(client, version = DEFAULT_VERSION)
              @service = 'Payout'
            end
          end
        end
      RUBY
      write(root, "lib/adyen/services/payout/reviewing_api.rb", <<~RUBY)
        module Adyen
          class ReviewingApi < Service
            def initialize(client, version = DEFAULT_VERSION)
              super(client, version, 'Payout')
            end

            # Cancel a payout
            def decline_third_party(request, headers: {})
              endpoint = build_endpoint('/declineThirdParty')

              action = { method: 'post', url: endpoint }
              @client.call_adyen_api(@service, action, request, headers, @version)
            end
          end
        end
      RUBY
      write(root, "lib/adyen/client.rb", <<~RUBY)
        module Adyen
          class Client
            def service_url_base(service)
              case service
              when 'Recurring', 'Payment', 'Payout'
                url = "https://pal-\#{@env}.adyen.com/pal/servlet/\#{service}"
              end
            end

            def auth_header(auth_type, faraday)
              case auth_type
              when "basic"
                faraday.request :authorization, :basic, @ws_user, @ws_password
              when "api-key"
                faraday.headers["x-api-key"] = @api_key
              when "oauth"
                faraday.headers["Authorization"] = "Bearer \#{@oauth_token}"
              end
            end
          end
        end
      RUBY
      write(root, "VERSION", "12.0.0\n")

      sdk = adyen_sdk(root, "payout")

      assert_nil sdk[:error]
      assert_equal "https://pal-test.adyen.com/pal/servlet/Payout/v68", sdk[:base]
      assert_equal ["Authorization: Basic", "x-api-key", "Authorization: Bearer"], sdk[:auth]
      assert_equal :alternatives, sdk[:auth_mode]

      operation = sdk[:operations].fetch("POST /declineThirdParty")

      assert_equal "ReviewingApi#decline_third_party", operation[:name]
      assert_equal "Cancel a payout", operation[:summary]
      # The Adyen SDK passes the body through as an untyped Hash and ships no
      # models, so it states neither of these and the report must say so.
      assert_nil operation[:required]
      assert_nil operation[:statuses]
    end
  end

  def test_the_plaid_extractor_reads_verb_path_credentials_required_fields_and_statuses
    Dir.mktmpdir do |root|
      write(root, "lib/plaid/version.rb", "module Plaid\n  VERSION = '51.0.0'\nend\n")
      write(root, "lib/plaid/api/plaid_api.rb", <<~RUBY)
        # The version of the OpenAPI document: 2020-09-14_1.740.1
        module Plaid
          class PlaidApi
            # Create a transfer
            # Use the `/transfer/create` endpoint to initiate a new transfer.
            # @param transfer_create_request [TransferCreateRequest]
            # @return [Array<(TransferCreateResponse, Integer, Hash)>]
            def transfer_create_with_http_info(transfer_create_request, opts = {})
              # resource path
              local_var_path = '/transfer/create'
              post_body = opts[:debug_body] || @api_client.object_to_http_body(transfer_create_request)
              return_type = opts[:debug_return_type] || 'TransferCreateResponse'
              auth_names = opts[:debug_auth_names] || ['clientId', 'secret']
              data, status_code, headers = @api_client.call_api(:POST, local_var_path, new_options)
            end
          end
        end
      RUBY
      write(root, "lib/plaid/models/transfer_create_request.rb", <<~RUBY)
        module Plaid
          class TransferCreateRequest
            def self.attribute_map
              {
                :'client_id' => :'client_id',
                :'access_token' => :'access_token',
                :'idempotency_key' => :'idempotency_key'
              }
            end

            def list_invalid_properties
              invalid_properties = Array.new
              if @access_token.nil?
                invalid_properties.push('access_token cannot be nil.')
              end
              invalid_properties
            end
          end
        end
      RUBY
      write(root, "lib/plaid/models/transfer_create_response.rb", <<~RUBY)
        module Plaid
          class TransferCreateResponse
            def self.openapi_types
              {
                :'transfer' => :'Transfer',
                :'status' => :'TransferStatus'
              }
            end
          end
        end
      RUBY
      write(root, "lib/plaid/models/transfer_status.rb", <<~RUBY)
        module Plaid
          class TransferStatus
            PENDING = "pending".freeze
            SETTLED = "settled".freeze
          end
        end
      RUBY
      write(root, "lib/plaid/configuration.rb", <<~RUBY)
        module Plaid
          class Configuration
            def auth_settings
              {
                'clientId' =>
                  {
                    type: 'api_key',
                    in: 'header',
                    key: 'PLAID-CLIENT-ID',
                    value: api_key_with_prefix('PLAID-CLIENT-ID')
                  },
                'secret' =>
                  {
                    type: 'api_key',
                    in: 'header',
                    key: 'PLAID-SECRET',
                    value: api_key_with_prefix('PLAID-SECRET')
                  },
              }
            end
          end
        end
      RUBY

      sdk = plaid_sdk(root)

      assert_nil sdk[:error]
      assert_equal :all, sdk[:auth_mode]

      operation = sdk[:operations].fetch("POST /transfer/create")

      assert_equal "PlaidApi#transfer_create", operation[:name]
      assert_equal "Create a transfer", operation[:summary]
      assert_equal %w[PLAID-CLIENT-ID PLAID-SECRET], operation[:auth]
      assert_equal ["access_token"], operation[:required]
      assert_equal %w[pending settled], operation[:statuses]
    end
  end

  def test_a_route_ignores_the_name_of_a_path_parameter_but_not_the_verb
    assert_equal route("get", "/transfers/{id}"), route("GET", "/transfers/{transferId}")
    refute_equal route("get", "/transfers/{id}"), route("post", "/transfers/{id}")
  end

  # A divergence has to name itself. "false" is not a finding.
  def test_a_field_divergence_says_which_way_it_goes
    verdict, detail = compare_lists(%w[amount webhook], %w[amount currency])

    assert_equal :differ, verdict
    assert_equal "only we send/require: webhook | only the SDK does: currency", detail
  end

  # Header names are case-insensitive on the wire, so this is a note, not a diff.
  def test_a_header_spelled_differently_is_agreement_with_a_note
    verdict, detail = compare_auth(["X-API-Key"], ["Authorization: Basic", "x-api-key"], :alternatives)

    assert_equal :same, verdict
    assert_equal "same header, spelled X-API-Key / x-api-key", detail
  end

  private

  def write(root, path, content)
    full = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end
end
