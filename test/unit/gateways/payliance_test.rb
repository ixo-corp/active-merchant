require 'test_helper'

class PaylianceTest < Test::Unit::TestCase
  include CommStub

  def setup
    @gateway = PaylianceGateway.new(
      card_secret_key: 'card1-key',
      ach_secret_key: 'ach-key',
      card_secret_key2: 'card2-key',
      rcc_secret_key: 'rcc-key'
    )
    @credit_card = credit_card('4242424242424242', month: 8, year: 2029, verification_value: '123')
    @amount = 1000
    @options = { order_id: 'ORDER-123', billing_address: address }
  end

  def teardown
    # Restore the default test mode for any test that toggled it.
    ActiveMerchant::Billing::Base.mode = :test
  end

  def test_required_credentials
    assert_raises(ArgumentError) { PaylianceGateway.new(ach_secret_key: 'ach-key') }
    assert_raises(ArgumentError) { PaylianceGateway.new(card_secret_key: 'card1-key') }

    # card_secret_key2 and rcc_secret_key are optional.
    assert_nothing_raised do
      PaylianceGateway.new(card_secret_key: 'card1-key', ach_secret_key: 'ach-key')
    end
  end

  def test_declared_class_attributes
    assert_equal %w[US], PaylianceGateway.supported_countries
    assert_equal 'USD', PaylianceGateway.default_currency
    assert_includes PaylianceGateway.supported_cardtypes, :visa
    assert_includes PaylianceGateway.supported_cardtypes, :master
    assert_equal 'https://www.payliance.com/', PaylianceGateway.homepage_url
    assert_equal 'Payliance', PaylianceGateway.display_name
    assert_equal :dollars, PaylianceGateway.money_format
  end

  def test_test_and_live_host_selection
    action = 'api/v1/card/sale'

    ActiveMerchant::Billing::Base.mode = :test
    assert_match %r{\Ahttps://staging\.api\.payliance\.com/}, @gateway.send(:url, action)

    ActiveMerchant::Billing::Base.mode = :production
    assert_match %r{\Ahttps://api\.payliance\.com/}, @gateway.send(:url, action)
  end

  def test_helper_bearer_key_selection
    # Card default selects the primary card key.
    assert_equal 'card1-key', @gateway.send(:select_key, :card, {})

    # card_key == 2 selects the second card location key.
    assert_equal 'card2-key', @gateway.send(:select_key, :card, { card_key: 2 })

    # Bank-account (Check) transactions select the ACH key by default.
    assert_equal 'ach-key', @gateway.send(:select_key, :check, {})

    # RCC SecCodes (IC2/ICL) select the RCC key.
    assert_equal 'rcc-key', @gateway.send(:select_key, :check, { sec_code: 'IC2' })
    assert_equal 'rcc-key', @gateway.send(:select_key, :check, { sec_code: 'ICL' })

    # RCC falls back to the ACH key when no RCC key is configured.
    gateway_without_rcc = PaylianceGateway.new(card_secret_key: 'card1-key', ach_secret_key: 'ach-key')
    assert_equal 'ach-key', gateway_without_rcc.send(:select_key, :check, { sec_code: 'IC2' })
    assert_equal 'ach-key', gateway_without_rcc.send(:select_key, :check, { sec_code: 'ICL' })
  end

  def test_timeouts_default_to_sixty_and_are_overridable
    assert_equal 60, PaylianceGateway.open_timeout
    assert_equal 60, PaylianceGateway.read_timeout

    @gateway.open_timeout = 15
    @gateway.read_timeout = 15
    assert_equal 15, @gateway.open_timeout
    assert_equal 15, @gateway.read_timeout

    # Overriding one instance must not change the class default.
    assert_equal 60, PaylianceGateway.open_timeout
    assert_equal 60, PaylianceGateway.read_timeout
  end

  # --- S2: card purchase and verify -------------------------------------------

  def test_successful_card_sale_body
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, @options)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/sale\z}, endpoint
      body = JSON.parse(data)
      assert_equal 'ORDER-123', body['uniqueRef']
      assert_equal '4242424242424242', body['cardNumber']
      assert_equal '0829', body['expirationDate']
      assert_equal '123', body['securityCode']
      assert_equal 'Longbob', body['firstName']
      assert_equal 'Longsen', body['lastName']
      assert_equal '10.00', body['amount']
      # Address fields from the billing address.
      assert_equal '456 My Street', body['address1']
      assert_equal 'Ottawa', body['city']
      assert_equal 'ON', body['state']
      assert_equal 'K1C2N6', body['zipCode']
      # Phone is reduced to digits only.
      assert_equal '5555555555', body['phone']
    end.respond_with(successful_card_sale_response)

    assert_success response
    # The authorization is the composite encoded string (see S5); it carries the
    # Payliance transactionId.
    assert_equal 'card1|sale|txn-abc-123|ORDER-123', response.authorization
  end

  def test_card_sale_omits_empty_fields
    card = credit_card('4242424242424242')
    card.verification_value = nil
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, card, { order_id: 'ORDER-9' })
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      # No security code sent when the card has none.
      assert_false body.key?('securityCode')
      # No address fields sent when there is no billing address.
      assert_false body.key?('address1')
      assert_false body.key?('city')
      assert_false body.key?('zipCode')
      assert_false body.key?('phone')
      assert_false body.key?('memo')
    end.respond_with(successful_card_sale_response)
  end

  def test_unique_ref_is_truncated_to_twenty_characters
    long_order = 'A' * 40
    captured = nil
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, { order_id: long_order })
    end.check_request do |_endpoint, data, _headers|
      captured = JSON.parse(data)['uniqueRef']
      assert_equal 20, captured.length
      assert_equal 'A' * 20, captured
    end.respond_with(successful_card_sale_response)
  end

  def test_unique_ref_is_generated_when_no_order_id
    captured = nil
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, {})
    end.check_request do |_endpoint, data, _headers|
      captured = JSON.parse(data)['uniqueRef']
      assert_not_nil captured
      assert captured.length <= 20
    end.respond_with(response_without_unique_ref)

    # The generated reference is echoed back into the response params.
    assert_equal captured, response.params['uniqueRef']
  end

  def test_card_sale_option_passthrough
    options = @options.merge(
      first_payment: true,
      payment_series: 'RECURRING',
      partial: true,
      transaction_type: 'MIT',
      network_id: 'NID-77',
      recurring_type: 'Scheduled',
      soft_descriptor: 'IXO*GIGGLE',
      convenience_fee: '1.50',
      memo: 'invoice 42'
    )
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, options)
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal true, body['firstPayment']
      assert_equal 'RECURRING', body['paymentSeries']
      assert_equal true, body['partial']
      assert_equal 'MIT', body['transactionType']
      assert_equal 'NID-77', body['networkId']
      assert_equal 'Scheduled', body['recurringType']
      assert_equal 'IXO*GIGGLE', body['softDescriptor']
      assert_equal '1.50', body['convenienceFee']
      assert_equal 'invoice 42', body['memo']
    end.respond_with(successful_card_sale_response)
  end

  def test_successful_verify_body_and_result
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/verify\z}, endpoint
      body = JSON.parse(data)
      assert_equal '4242424242424242', body['cardNumber']
      assert_equal '0829', body['expirationDate']
      assert_equal 'Longbob', body['firstName']
      assert_equal 'Longsen', body['lastName']
      assert_equal 'K1C2N6', body['zipCode']
      assert_equal '123', body['securityCode']
    end.respond_with(successful_verify_response)

    assert_success response
    # Verify params carry the informational fields.
    assert_equal 'Debit', response.params['verifyType']
    assert_equal 'Enabled', response.params['verifySale']
    assert_equal 'Enabled', response.params['verifyFund']
    assert_equal 'Test Bank', response.params['issuer']
    assert_equal 'Consumer', response.params['category']
    assert_equal 'US', response.params['country']
  end

  def test_verify_passes_optional_acct_name_match
    stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options.merge(acct_name_match: 'Longbob Longsen'))
    end.check_request do |_endpoint, data, _headers|
      assert_equal 'Longbob Longsen', JSON.parse(data)['acctNameMatch']
    end.respond_with(successful_verify_response)
  end

  def test_verify_requires_zip_code
    assert_raises(ArgumentError) { @gateway.verify(@credit_card, {}) }
  end

  def test_verify_succeeds_on_network_response_85
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options)
    end.respond_with(successful_verify_response(network_response: '85'))

    assert_success response
  end

  def test_verify_rejects_credit_card_when_requested
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options.merge(reject_credit_cards: true))
    end.respond_with(successful_verify_response(verify_type: 'Credit'))

    assert_failure response
  end

  def test_verify_fails_when_sale_or_fund_not_enabled
    sale_disabled = stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options)
    end.respond_with(successful_verify_response(verify_sale: 'Not Enabled'))
    assert_failure sale_disabled

    fund_disabled = stub_comms(@gateway, :ssl_post) do
      @gateway.verify(@credit_card, @options)
    end.respond_with(successful_verify_response(verify_fund: 'Not Enabled'))
    assert_failure fund_disabled
  end

  # --- S3: ACH/RCC echeck debit -----------------------------------------------

  def test_successful_echeck_debit_body
    bank_account = check(account_type: 'checking')
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, bank_account, { order_id: 'ACH-ORDER-1' })
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/echeck/debit\z}, endpoint
      body = JSON.parse(data)
      assert_equal 'ACH-ORDER-1', body['UniqueTranId']
      assert_equal '244183602', body['Routing']
      assert_equal '15378535', body['AccountNumber']
      assert_equal '10.00', body['CheckAmount']
      assert_equal 'checking', body['AccountType']
      assert_equal 'Jim', body['FirstName']
      assert_equal 'Smith', body['LastName']
    end.respond_with(successful_echeck_debit_response)
  end

  def test_unique_tran_id_is_truncated_to_fifty_characters
    bank_account = check
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, bank_account, { order_id: 'A' * 80 })
    end.check_request do |_endpoint, data, _headers|
      assert_equal 50, JSON.parse(data)['UniqueTranId'].length
    end.respond_with(successful_echeck_debit_response)
  end

  def test_sec_code_defaults_and_field_requirements
    # Consumer (personal) account defaults to PPD, no CompanyName.
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check(account_holder_type: 'personal'), {})
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal 'PPD', body['SecCode']
      assert_false body.key?('CompanyName')
    end.respond_with(successful_echeck_debit_response)

    # Business account defaults to CCD and carries CompanyName.
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check(account_holder_type: 'business'), {})
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal 'CCD', body['SecCode']
      assert_equal 'Jim Smith', body['CompanyName']
    end.respond_with(successful_echeck_debit_response)

    # An unrecognised SecCode passes through unchanged (no raise, ssl_post invoked).
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check, { sec_code: 'XYZ' })
    end.check_request do |_endpoint, data, _headers|
      assert_equal 'XYZ', JSON.parse(data)['SecCode']
    end.respond_with(successful_echeck_debit_response)
  end

  def test_missing_required_fields_for_known_sec_codes_raise_without_http_call
    # WEB requires WebType.
    @gateway.expects(:ssl_post).never
    error = assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'WEB' })
    end
    assert_match(/WebType/, error.message)
  end

  def test_missing_orig_sec_code_for_boc_and_icl_raises_without_http_call
    @gateway.expects(:ssl_post).never
    boc_error = assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'BOC' })
    end
    assert_match(/OrigSecCode/, boc_error.message)
    icl_error = assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'ICL' })
    end
    assert_match(/OrigSecCode/, icl_error.message)
  end

  def test_missing_first_name_for_ic2_raises_without_http_call
    nameless = check
    nameless.first_name = nil
    @gateway.expects(:ssl_post).never
    error = assert_raises(ArgumentError) do
      @gateway.purchase(@amount, nameless, { sec_code: 'IC2', orig_sec_code: 'PPD' })
    end
    assert_match(/FirstName/, error.message)
  end

  def test_rcc_key_selection_and_prenote
    # IC2 selects the RCC Bearer key.
    %w[IC2 ICL].each do |rcc_code|
      options = { sec_code: rcc_code }
      options[:orig_sec_code] = 'PPD' if rcc_code == 'ICL'
      stub_comms(@gateway, :ssl_post) do
        @gateway.purchase(@amount, check, options)
      end.check_request do |_endpoint, _data, headers|
        assert_equal 'Bearer rcc-key', headers['Authorization']
      end.respond_with(successful_echeck_debit_response)
    end

    # Without an RCC key configured, IC2/ICL fall back to the ACH key.
    gateway_without_rcc = PaylianceGateway.new(card_secret_key: 'card1-key', ach_secret_key: 'ach-key')
    stub_comms(gateway_without_rcc, :ssl_post) do
      gateway_without_rcc.purchase(@amount, check, { sec_code: 'IC2' })
    end.check_request do |_endpoint, _data, headers|
      assert_equal 'Bearer ach-key', headers['Authorization']
    end.respond_with(successful_echeck_debit_response)

    # A 0.00 amount is sent as a pre-note.
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(0, check, {})
    end.check_request do |_endpoint, data, _headers|
      assert_equal '0.00', JSON.parse(data)['CheckAmount']
    end.respond_with(successful_echeck_debit_response)
  end

  def test_echeck_debit_option_passthrough
    options = {
      order_id: 'ACH-OPT-1',
      sec_code: 'WEB',
      web_type: 'S',
      custom_descriptor: 'GIGGLE*ACH',
      is_same_day: true,
      future_date: '2026-12-31',
      micro_entry: true,
      check_number: '1042'
    }
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check, options)
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal 'WEB', body['SecCode']
      assert_equal 'S', body['WebType']
      assert_equal 'GIGGLE*ACH', body['customDescriptor']
      assert_equal true, body['IsSameDay']
      assert_equal '2026-12-31', body['FutureDate']
      assert_equal true, body['MicroEntry']
      assert_equal '1042', body['CheckNumber']
    end.respond_with(successful_echeck_debit_response)
  end

  def test_boc_and_icl_pass_orig_sec_code
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check, { sec_code: 'BOC', orig_sec_code: 'PPD' })
    end.check_request do |_endpoint, data, _headers|
      assert_equal 'PPD', JSON.parse(data)['OrigSecCode']
    end.respond_with(successful_echeck_debit_response)
  end

  # --- S4: dual card/bank result mapping and error-code table ------------------

  def test_card_completed_and_partial_completed_are_success
    completed = card_purchase_with(card_response(transaction_status: 'COMPLETED', transaction_id: 'txn-1'))
    assert_success completed
    assert_nil completed.params['pending']

    partial = card_purchase_with(card_response(transaction_status: 'PARTIAL_COMPLETED', transaction_id: 'txn-2'))
    assert_success partial
  end

  def test_card_error_failed_and_partial_failed_are_failures
    %w[ERROR FAILED PARTIAL_FAILED].each do |status|
      response = card_purchase_with(card_response(transaction_status: status, transaction_id: 'txn-x'))
      assert_failure response
      assert_nil response.params['pending']
    end
  end

  def test_card_unknown_and_authorized_incomplete_are_pending
    ['UNKNOWN', 'Authorized Incomplete'].each do |status|
      # successful=true is deliberately present to prove it is never approval on
      # its own: a non-final status is still pending.
      response = card_purchase_with(card_response(transaction_status: status, transaction_id: 'txn-y', successful: true))
      assert_failure response
      assert_equal true, response.params['pending']
    end
  end

  def test_successful_flag_alone_is_never_approved
    response = card_purchase_with(card_response(transaction_status: 'UNKNOWN', transaction_id: 'txn-z', successful: true))
    assert_false response.success?
    assert_equal true, response.params['pending']
  end

  def test_card_sale_without_transaction_id_is_pending_and_recoverable
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, @options)
    end.respond_with(card_response(transaction_status: 'COMPLETED', transaction_id: nil, successful: true))

    assert_failure response
    assert_equal true, response.params['pending']
    # The uniqueRef is echoed so the caller can resolve the sale with retrieve.
    assert_equal 'ORDER-123', response.params['uniqueRef']
  end

  def test_connection_error_returns_pending_with_unique_ref
    @gateway.expects(:ssl_post).raises(ActiveMerchant::ConnectionError.new('The connection timed out', nil))

    response = @gateway.purchase(@amount, @credit_card, @options)
    assert_failure response
    assert_equal true, response.params['pending']
    assert_equal 'ORDER-123', response.params['uniqueRef']
    assert_equal 'ORDER-123', response.authorization
  end

  def test_non_403_response_error_returns_pending
    http_response = stub(code: '500', body: '{}', message: 'Internal Server Error')
    @gateway.expects(:ssl_post).raises(ActiveMerchant::ResponseError.new(http_response))

    response = @gateway.purchase(@amount, @credit_card, @options)
    assert_failure response
    assert_equal true, response.params['pending']
    assert_equal 'ORDER-123', response.params['uniqueRef']
  end

  def test_http_403_is_a_config_error
    http_response = stub(code: '403', body: '{}', message: 'Forbidden')
    @gateway.expects(:ssl_post).raises(ActiveMerchant::ResponseError.new(http_response))

    response = @gateway.purchase(@amount, @credit_card, @options)
    assert_failure response
    assert_equal 'config_error', response.error_code
    # A config error is not a recoverable pending result.
    assert_not_equal true, response.params['pending']
  end

  def test_partial_authorization_exposes_requested_and_captured_amounts
    response = card_purchase_with(
      card_response(transaction_status: 'PARTIAL_COMPLETED', transaction_id: 'txn-p', partial_amount: '5.00')
    )
    assert_success response
    assert_equal '10.00', response.params['requested_amount']
    assert_equal '5.00', response.params['captured_amount']
  end

  def test_card_response_exposes_informational_params
    response = card_purchase_with(
      card_response(
        transaction_status: 'COMPLETED',
        transaction_id: 'txn-info',
        extra: {
          network: 'Visa',
          networkResponse: '00',
          approvalCode: 'APP123',
          avsResponse: 'Y',
          securityResponse: 'M',
          macCode: '24',
          networkId: 'NID-1'
        }
      )
    )
    assert_success response
    assert_equal 'Visa', response.params['network']
    assert_equal '00', response.params['networkResponse']
    assert_equal 'APP123', response.params['approvalCode']
    assert_equal 'Y', response.params['avsResponse']
    assert_equal 'M', response.params['securityResponse']
    # macCode is exposed for retry logic (01 new account info, 03 do not retry,
    # 24-30 retry after timed intervals).
    assert_equal '24', response.params['macCode']
    assert_equal 'NID-1', response.params['networkId']
    # AVS/CVV are informational only, never mapped to an error.
    assert_nil response.error_code
    assert_equal 'Y', response.avs_result['code']
    assert_equal 'M', response.cvv_result['code']
  end

  def test_bank_validation_code_one_is_success_pending_with_authorization
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, check, { order_id: 'ACH-1' })
    end.respond_with(successful_echeck_debit_response)

    assert_success response
    assert_equal true, response.params['pending']
    # The authorization is the composite encoded string (see S5); it carries the
    # bank AuthorizationId.
    assert_match(/ach-auth-555/, response.authorization)
  end

  def test_bank_non_one_validation_codes_are_failures
    {
      21 => 'Invalid Fed ACH routing number',
      33 => 'Duplicate transaction id',
      38 => 'Unauthorized SEC type'
    }.each do |code, message|
      response = stub_comms(@gateway, :ssl_post) do
        @gateway.purchase(@amount, check, { order_id: 'ACH-F' })
      end.respond_with(bank_response(validation_code: code, message: message))

      assert_failure response
      assert_equal 'processing_error', response.error_code
      assert_equal message, response.message
    end
  end

  def test_card_error_code_table
    cases = {
      card_response(transaction_status: 'FAILED', message: 'Insufficient funds available') => 'card_declined',
      card_response(transaction_status: 'FAILED', message: 'Do Not Honor') => 'card_declined',
      card_response(transaction_status: 'FAILED', code: '05') => 'card_declined',
      card_response(transaction_status: 'FAILED', code: '51') => 'card_declined',
      card_response(transaction_status: 'FAILED', code: '54') => 'expired_card',
      card_response(transaction_status: 'FAILED', code: '14') => 'invalid_number',
      card_response(transaction_status: 'FAILED', code: '41') => 'pick_up_card',
      card_response(transaction_status: 'FAILED', code: '43') => 'pick_up_card',
      card_response(transaction_status: 'FAILED', code: '59') => 'processing_error',
      card_response(transaction_status: 'FAILED', code: '91') => 'processing_error',
      card_response(transaction_status: 'FAILED', code: '96') => 'processing_error',
      card_response(transaction_status: 'FAILED', message: 'Duplicate uniqueRef') => 'processing_error',
      card_response(transaction_status: 'FAILED', message: 'Invalid request data') => 'processing_error',
      card_response(transaction_status: 'ERROR', message: 'Transaction not found') => 'processing_error'
    }
    cases.each do |response_json, expected_code|
      response = card_purchase_with(response_json)
      assert_failure response
      assert_equal expected_code, response.error_code, "expected #{expected_code} for #{response_json}"
    end
  end

  def test_error_response_keeps_original_payliance_code_and_message
    response = card_purchase_with(card_response(transaction_status: 'FAILED', code: '54', message: 'Card expired'))
    assert_failure response
    assert_equal 'expired_card', response.error_code
    # The original Payliance code and message remain in params.
    assert_equal '54', response.params['code']
    assert_equal 'Card expired', response.params['message']
  end

  def test_zz_decline_with_successful_true_is_a_failure
    response = card_purchase_with(
      card_response(transaction_status: 'FAILED', successful: true, message: 'Declined',
                    extra: { networkResponse: 'ZZ', code: 'ZZ' })
    )
    assert_failure response
    assert_equal true, response.params['successful']
  end

  # --- S5: credit, void, refund, retrieve, authorization encoding --------------

  def test_credit_card_calls_card_fund
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.credit(@amount, @credit_card, @options)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/fund\z}, endpoint
      body = JSON.parse(data)
      assert_equal '4242424242424242', body['cardNumber']
      assert_equal '10.00', body['amount']
    end.respond_with(successful_card_operation_response)

    assert_success response
  end

  def test_credit_bank_calls_echeck_credit
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.credit(@amount, check, { order_id: 'CR-1' })
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/echeck/credit\z}, endpoint
      body = JSON.parse(data)
      assert_equal '244183602', body['Routing']
      assert_equal '10.00', body['CheckAmount']
    end.respond_with(successful_echeck_operation_response)

    assert_success response
  end

  def test_rcc_credit_is_rejected
    @gateway.expects(:ssl_post).never
    %w[IC2 ICL].each do |rcc_code|
      response = @gateway.credit(@amount, check, { sec_code: rcc_code })
      assert_failure response
    end
  end

  def test_card_void_uses_transaction_id_for_guid
    auth = "card1|sale|#{guid_reference}|ORDER-9"
    stub_comms(@gateway, :ssl_post) do
      @gateway.void(auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/void\z}, endpoint
      body = JSON.parse(data)
      assert_equal guid_reference, body['transactionId']
      assert_false body.key?('uniqueRef')
    end.respond_with(successful_card_operation_response)
  end

  def test_card_void_uses_unique_ref_when_reference_is_not_a_guid
    auth = 'card1|sale|short-id|ORDER-9'
    stub_comms(@gateway, :ssl_post) do
      @gateway.void(auth)
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal 'ORDER-9', body['uniqueRef']
      assert_false body.key?('transactionId')
    end.respond_with(successful_card_operation_response)
  end

  def test_card_fund_cannot_be_voided_or_refunded
    auth = "card1|fund|#{guid_reference}|ORDER-9"
    @gateway.expects(:ssl_post).never
    assert_failure @gateway.void(auth)
    assert_failure @gateway.refund(@amount, auth)
  end

  def test_echeck_void_by_authorization_id
    auth = 'ach|debit|ach-auth-9|TRAN-9'
    stub_comms(@gateway, :ssl_post) do
      @gateway.void(auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/echeck/void\z}, endpoint
      assert_equal 'ach-auth-9', JSON.parse(data)['AuthorizationId']
    end.respond_with(successful_echeck_operation_response)
  end

  def test_card_refund_sends_partial_amount_and_transaction_id
    auth = "card1|sale|#{guid_reference}|ORDER-9"
    stub_comms(@gateway, :ssl_post) do
      @gateway.refund(500, auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/refund\z}, endpoint
      body = JSON.parse(data)
      assert_equal '5.00', body['amount']
      assert_equal guid_reference, body['transactionId']
    end.respond_with(successful_card_operation_response)
  end

  def test_card_refund_not_settled_is_a_state_error
    auth = "card1|sale|#{guid_reference}|ORDER-9"
    response = stub_comms(@gateway, :ssl_post) do
      @gateway.refund(@amount, auth)
    end.respond_with(card_response(transaction_status: 'FAILED', message: 'The sale has not been settled'))

    assert_failure response
    # Reported as a transaction-state error so the caller can retry as a void.
    assert_equal 'processing_error', response.error_code
  end

  def test_echeck_refund_full_amount_by_authorization_id
    auth = 'ach|debit|ach-auth-9|TRAN-9'
    stub_comms(@gateway, :ssl_post) do
      @gateway.refund(@amount, auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/echeck/refund\z}, endpoint
      body = JSON.parse(data)
      assert_equal 'ach-auth-9', body['AuthorizationId']
      # ACH refund is full-amount only: no CheckAmount override is sent.
      assert_false body.key?('CheckAmount')
    end.respond_with(successful_echeck_operation_response)
  end

  def test_echeck_credit_is_not_refundable
    auth = 'ach|credit|ach-auth-9|TRAN-9'
    @gateway.expects(:ssl_post).never
    assert_failure @gateway.refund(@amount, auth)
  end

  def test_card_retrieve_by_transaction_id
    auth = "card1|sale|#{guid_reference}|ORDER-9"
    stub_comms(@gateway, :ssl_post) do
      @gateway.retrieve(auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/card/retrieve\z}, endpoint
      assert_equal guid_reference, JSON.parse(data)['transactionId']
    end.respond_with(successful_card_operation_response)
  end

  def test_retrieve_and_ach_status_mapping
    auth = 'ach|debit|ach-auth-9|TRAN-9'

    # Status 16 is a settled success; success? follows the ACH status only, and the
    # ReturnCode is exposed in params. R01 is descriptive only and does not change
    # success?.
    r16 = stub_comms(@gateway, :ssl_post) do
      @gateway.retrieve(auth)
    end.check_request do |endpoint, data, _headers|
      assert_match %r{/api/v1/echeck/retrieve\z}, endpoint
      assert_equal 'ach-auth-9', JSON.parse(data)['AuthorizationId']
    end.respond_with(echeck_retrieve_response(status: 16, return_code: 'R01'))
    assert_success r16
    assert_equal 'R01', r16.params['return_code']

    # R02 and all other R-codes keep the NACHA code in params['return_code']; status
    # 16 stays a success (no precedence between status and ReturnCode).
    r02 = stub_comms(@gateway, :ssl_post) do
      @gateway.retrieve(auth)
    end.respond_with(echeck_retrieve_response(status: 16, return_code: 'R02'))
    assert_success r02
    assert_equal 'R02', r02.params['return_code']

    # 1/8/24 are failures.
    [1, 8, 24].each do |status|
      response = stub_comms(@gateway, :ssl_post) do
        @gateway.retrieve(auth)
      end.respond_with(echeck_retrieve_response(status: status))
      assert_failure response
    end

    # 32 is voided.
    voided = stub_comms(@gateway, :ssl_post) do
      @gateway.retrieve(auth)
    end.respond_with(echeck_retrieve_response(status: 32))
    assert_failure voided
    assert_equal true, voided.params['voided']

    # 2/4 are pending.
    [2, 4].each do |status|
      response = stub_comms(@gateway, :ssl_post) do
        @gateway.retrieve(auth)
      end.respond_with(echeck_retrieve_response(status: status))
      assert_failure response
      assert_equal true, response.params['pending']
    end
  end

  def test_authorization_string_round_trips
    card_auth = @gateway.send(
      :build_authorization, 'api/v1/card/sale', :card, { card_key: 2 },
      { 'transactionId' => guid_reference, 'uniqueRef' => 'REF-1' }
    )
    parsed = @gateway.send(:parse_authorization, card_auth)
    assert_equal 'card2', parsed[:set]
    assert_equal guid_reference, parsed[:payliance_id]
    assert_equal 'REF-1', parsed[:merchant_ref]

    # IC2 and ICL both encode as rcc.
    %w[IC2 ICL].each do |rcc_code|
      rcc_auth = @gateway.send(
        :build_authorization, 'api/v1/echeck/debit', :check, { sec_code: rcc_code },
        { 'AuthorizationId' => 'auth-1', 'UniqueTranId' => 'TRAN-1' }
      )
      rcc_parsed = @gateway.send(:parse_authorization, rcc_auth)
      assert_equal 'rcc', rcc_parsed[:set]
      assert_equal 'auth-1', rcc_parsed[:payliance_id]
      assert_equal 'TRAN-1', rcc_parsed[:merchant_ref]
    end
  end

  def test_void_with_unparseable_authorization
    @gateway.expects(:ssl_post).never

    # Blank, delimiter-less and foreign (unknown credential set) authorizations all
    # return a clear failure rather than raising.
    assert_failure @gateway.void('')
    assert_failure @gateway.void('garbage-no-delimiters')
    assert_failure @gateway.void('foreign|sale|id|ref')
    assert_failure @gateway.refund(@amount, nil)
    assert_failure @gateway.retrieve('foreign|debit|id|ref')
  end

  # --- S6: gateway-level reporting and scrubbing -------------------------------

  def test_query_chargebacks_endpoint_and_window
    start_time = Time.utc(2026, 12, 7, 0, 0, 0)
    end_time = Time.utc(2026, 12, 7, 23, 0, 0)

    response = stub_comms(@gateway, :ssl_post) do
      @gateway.query_chargebacks(start_time, end_time)
    end.check_request do |endpoint, data, headers|
      assert_match %r{/api/v1/card/querychargebacks\z}, endpoint
      body = JSON.parse(data)
      assert_equal '2026-12-07T00:00:00Z', body['startTime']
      assert_equal '2026-12-07T23:00:00Z', body['endTime']
      # The card location Bearer key authenticates the call.
      assert_equal 'Bearer card1-key', headers['Authorization']
    end.respond_with(chargebacks_response)

    assert_success response
    # Rows are returned unmodified.
    assert_equal 2, response.params['rows'].length
    assert_equal 'CB-1', response.params['rows'].first['chargebackId']
  end

  def test_query_chargebacks_paging
    start_time = Time.utc(2026, 12, 7, 0, 0, 0)
    end_time = Time.utc(2026, 12, 7, 1, 0, 0)

    stub_comms(@gateway, :ssl_post) do
      @gateway.query_chargebacks(start_time, end_time, { page_id: 'PAGE-2' })
    end.check_request do |_endpoint, data, _headers|
      assert_equal 'PAGE-2', JSON.parse(data)['pageId']
    end.respond_with(chargebacks_response)
  end

  def test_query_returns_endpoint_and_first_call_is_paged
    start_time = Time.utc(2026, 12, 7, 0, 0, 0)
    end_time = Time.utc(2026, 12, 7, 23, 0, 0)

    response = stub_comms(@gateway, :ssl_post) do
      @gateway.query_returns(start_time, end_time)
    end.check_request do |endpoint, data, headers|
      assert_match %r{/api/v1/echeck/queryreturns\z}, endpoint
      body = JSON.parse(data)
      assert_equal '2026-12-07T00:00:00Z', body['StartTime']
      assert_equal '2026-12-07T23:00:00Z', body['EndTime']
      # First ACH call opts into paged results.
      assert_equal 'PAGED', body['Paging']
      assert_false body.key?('PageId')
      # The ACH location Bearer key authenticates the call.
      assert_equal 'Bearer ach-key', headers['Authorization']
    end.respond_with(returns_response)

    assert_success response
  end

  def test_query_returns_paging_and_rows_unmodified
    start_time = Time.utc(2026, 12, 7, 0, 0, 0)
    end_time = Time.utc(2026, 12, 7, 1, 0, 0)

    response = stub_comms(@gateway, :ssl_post) do
      @gateway.query_returns(start_time, end_time, { page_id: 'PAGE-3' })
    end.check_request do |_endpoint, data, _headers|
      body = JSON.parse(data)
      assert_equal 'PAGE-3', body['PageId']
      assert_false body.key?('Paging')
    end.respond_with(returns_response)

    # Rows are returned unmodified: the NACHA ReturnCode stays on the row and no
    # R-code mapping (no top-level return_code) is applied to reporting rows.
    rows = response.params['rows']
    assert_equal 'R01', rows.first['ReturnCode']
    assert_equal 'R02', rows.last['ReturnCode']
    assert_nil response.params['return_code']
  end

  def test_reporting_window_of_24_hours_or_longer_raises
    start_time = Time.utc(2026, 12, 7, 0, 0, 0)
    end_time = start_time + (24 * 60 * 60)

    @gateway.expects(:ssl_post).never
    assert_raises(ArgumentError) { @gateway.query_chargebacks(start_time, end_time) }
    assert_raises(ArgumentError) { @gateway.query_returns(start_time, end_time) }
  end

  def test_transcript_scrubbing
    assert @gateway.supports_scrubbing?
    assert_equal post_scrubbed, @gateway.scrub(pre_scrubbed)

    scrubbed = @gateway.scrub(pre_scrubbed)
    # No sensitive value survives the scrub.
    assert_false scrubbed.include?('ach-secret-key-123')
    assert_false scrubbed.include?('4242424242424242')
    assert_false scrubbed.include?('244183602')
    assert_false scrubbed.include?('15378535')
    assert_false scrubbed.include?('"securityCode\\":\\"123')
  end

  private

  def chargebacks_response
    {
      successful: true,
      rows: [
        { chargebackId: 'CB-1', amount: '10.00', reasonCode: '4853' },
        { chargebackId: 'CB-2', amount: '25.00', reasonCode: '4855' }
      ]
    }.to_json
  end

  def returns_response
    {
      successful: true,
      rows: [
        { AuthorizationId: 'ach-auth-1', ReturnCode: 'R01' },
        { AuthorizationId: 'ach-auth-2', ReturnCode: 'R02' }
      ]
    }.to_json
  end

  def pre_scrubbed
    <<~TRANSCRIPT
      opening connection to staging.api.payliance.com:443...\nopened\nstarting SSL for staging.api.payliance.com:443...\nSSL established\n<- "POST /api/v1/echeck/debit HTTP/1.1\\r\\nContent-Type: application/json\\r\\nAuthorization: Bearer ach-secret-key-123\\r\\n\\r\\n"\n<- "{\\"UniqueTranId\\":\\"TRAN-1\\",\\"Routing\\":\\"244183602\\",\\"AccountNumber\\":\\"15378535\\",\\"cardNumber\\":\\"4242424242424242\\",\\"securityCode\\":\\"123\\"}"\n-> "HTTP/1.1 200 OK\\r\\n"\n
    TRANSCRIPT
  end

  def post_scrubbed
    <<~TRANSCRIPT
      opening connection to staging.api.payliance.com:443...\nopened\nstarting SSL for staging.api.payliance.com:443...\nSSL established\n<- "POST /api/v1/echeck/debit HTTP/1.1\\r\\nContent-Type: application/json\\r\\nAuthorization: Bearer [REDACTED]\\r\\n\\r\\n"\n<- "{\\"UniqueTranId\\":\\"TRAN-1\\",\\"Routing\\":\\"[REDACTED]\\",\\"AccountNumber\\":\\"[REDACTED]\\",\\"cardNumber\\":\\"[REDACTED]\\",\\"securityCode\\":\\"[REDACTED]\\"}"\n-> "HTTP/1.1 200 OK\\r\\n"\n
    TRANSCRIPT
  end


  def successful_card_sale_response
    {
      successful: true,
      transactionStatus: 'COMPLETED',
      transactionId: 'txn-abc-123',
      uniqueRef: 'ORDER-123',
      networkResponse: '00',
      message: 'Approved'
    }.to_json
  end

  # A 36-character GUID used as a card transactionId reference.
  def guid_reference
    '11111111-1111-1111-1111-111111111111'
  end

  def successful_card_operation_response
    {
      successful: true,
      transactionStatus: 'COMPLETED',
      transactionId: 'txn-op-1',
      message: 'OK'
    }.to_json
  end

  def successful_echeck_operation_response
    {
      successful: true,
      ValidationCode: 1,
      AuthorizationId: 'ach-auth-op',
      message: 'OK'
    }.to_json
  end

  # Builds an echeck/retrieve response body with the ACH Status and an optional
  # NACHA ReturnCode.
  def echeck_retrieve_response(status:, return_code: nil)
    body = { successful: true, Status: status, AuthorizationId: 'ach-auth-9' }
    body[:ReturnCode] = return_code if return_code
    body.to_json
  end

  def successful_echeck_debit_response
    {
      successful: true,
      ValidationCode: 1,
      AuthorizationId: 'ach-auth-555',
      message: 'Accepted'
    }.to_json
  end

  def response_without_unique_ref
    {
      successful: true,
      transactionStatus: 'COMPLETED',
      transactionId: 'txn-xyz-999',
      message: 'Approved'
    }.to_json
  end

  # Runs a card purchase against the given raw JSON response.
  def card_purchase_with(response_json)
    stub_comms(@gateway, :ssl_post) do
      @gateway.purchase(@amount, @credit_card, @options)
    end.respond_with(response_json)
  end

  # Builds a Giggle-staging-style card response body.
  def card_response(transaction_status:, transaction_id: 'txn-default', successful: nil,
                    message: nil, code: nil, partial_amount: nil, extra: {})
    body = { transactionStatus: transaction_status }
    body[:transactionId] = transaction_id unless transaction_id.nil?
    body[:successful] = successful unless successful.nil?
    body[:message] = message unless message.nil?
    body[:code] = code unless code.nil?
    body[:partialAmount] = partial_amount unless partial_amount.nil?
    body.merge(extra).to_json
  end

  # Builds a bank (ACH) debit response body.
  def bank_response(validation_code:, message: nil, successful: false)
    body = { ValidationCode: validation_code, successful: successful }
    body[:message] = message unless message.nil?
    body.to_json
  end

  def successful_verify_response(network_response: '00', verify_type: 'Debit', verify_sale: 'Enabled', verify_fund: 'Enabled')
    {
      successful: true,
      networkResponse: network_response,
      issuer: 'Test Bank',
      verifyType: verify_type,
      verifySale: verify_sale,
      verifyFund: verify_fund,
      category: 'Consumer',
      country: 'US',
      acctNameMatch: 'Match',
      message: 'Verified'
    }.to_json
  end
end
