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
    assert_equal 'txn-abc-123', response.authorization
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
    assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'WEB' })
    end
  end

  def test_missing_orig_sec_code_for_boc_and_icl_raises_without_http_call
    @gateway.expects(:ssl_post).never
    assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'BOC' })
    end
    assert_raises(ArgumentError) do
      @gateway.purchase(@amount, check, { sec_code: 'ICL' })
    end
  end

  def test_missing_first_name_for_ic2_raises_without_http_call
    nameless = check
    nameless.first_name = nil
    @gateway.expects(:ssl_post).never
    assert_raises(ArgumentError) do
      @gateway.purchase(@amount, nameless, { sec_code: 'IC2', orig_sec_code: 'PPD' })
    end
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

  private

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
