require 'test_helper'

# Remote test template for the Payliance gateway (IXOPAY initiative PBP-1551).
#
# These tests are NOT run in CI: they require real Payliance staging credentials
# in test/fixtures.yml under the `payliance:` key and are executed locally with
# `bundle exec rake test:remote`. Without credentials the suite reports a
# credential-missing / skipped result; it is not asserted that live transactions
# pass. Modelled on remote_airwallex_test.rb.
#
# AI-Modifiable: Yes
class RemotePaylianceTest < Test::Unit::TestCase
  # AI-Modifiable: Yes
  def setup
    @gateway = PaylianceGateway.new(fixtures(:payliance))

    @amount = 1000 # $10.00 in ActiveMerchant cents
    @partial_amount = 500
    @prenote_amount = 0

    @credit_card = credit_card('4242424242424242')
    @declined_card = credit_card('4000000000000002')

    # Consumer (PPD) and business (CCD) bank accounts, plus an RCC check.
    @check = check(account_holder_type: 'personal')
    @business_check = check(account_holder_type: 'business', name: 'Widgets LLC')
    @rcc_check = check(account_holder_type: 'personal')

    @options = {
      order_id: generate_unique_id[0, 20],
      billing_address: address,
      memo: 'a test transaction'
    }
    @echeck_options = { order_id: generate_unique_id[0, 50] }
  end

  # --- Card sale (purchase) -------------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_card_purchase
    response = @gateway.purchase(@amount, @credit_card, @options)
    assert_success response
    assert_not_nil response.authorization
  end

  # AI-Modifiable: Yes
  def test_failed_card_purchase
    response = @gateway.purchase(@amount, @declined_card, @options)
    assert_failure response
    assert_not_nil response.error_code
  end

  # AI-Modifiable: Yes
  def test_successful_card_purchase_with_partial_approval
    response = @gateway.purchase(@amount, @credit_card, @options.merge(partial: true))
    assert_success response
  end

  # --- Echeck debit (ACH / RCC) --------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_echeck_debit_ppd
    response = @gateway.purchase(@amount, @check, @echeck_options)
    assert_success response
    assert_not_nil response.authorization
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_debit_ccd_business
    response = @gateway.purchase(@amount, @business_check, @echeck_options)
    assert_success response
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_prenote
    response = @gateway.purchase(@prenote_amount, @check, @echeck_options)
    assert_success response
  end

  # AI-Modifiable: Yes
  def test_successful_rcc_debit
    response = @gateway.purchase(@amount, @rcc_check, @echeck_options.merge(sec_code: 'IC2'))
    assert_success response
  end

  # --- Verify ---------------------------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_verify
    response = @gateway.verify(@credit_card, @options)
    assert_success response
  end

  # AI-Modifiable: Yes
  def test_failed_verify
    response = @gateway.verify(@declined_card, @options)
    assert_failure response
  end

  # --- Credit (payout) ------------------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_card_credit
    response = @gateway.credit(@amount, @credit_card, @options)
    assert_success response
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_credit
    response = @gateway.credit(@amount, @check, @echeck_options)
    assert_success response
  end

  # AI-Modifiable: Yes
  def test_rcc_credit_is_rejected
    response = @gateway.credit(@amount, @rcc_check, @echeck_options.merge(sec_code: 'IC2'))
    assert_failure response
  end

  # --- Void / refund --------------------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_card_void
    purchase = @gateway.purchase(@amount, @credit_card, @options)
    assert_success purchase

    void = @gateway.void(purchase.authorization, @options)
    assert_success void
  end

  # AI-Modifiable: Yes
  def test_successful_card_refund
    purchase = @gateway.purchase(@amount, @credit_card, @options)
    assert_success purchase

    refund = @gateway.refund(@amount, purchase.authorization, @options)
    assert_success refund
  end

  # AI-Modifiable: Yes
  def test_successful_partial_card_refund
    purchase = @gateway.purchase(@amount, @credit_card, @options)
    assert_success purchase

    refund = @gateway.refund(@partial_amount, purchase.authorization, @options)
    assert_success refund
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_void
    debit = @gateway.purchase(@amount, @check, @echeck_options)
    assert_success debit

    void = @gateway.void(debit.authorization, @echeck_options)
    assert_success void
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_refund
    debit = @gateway.purchase(@amount, @check, @echeck_options)
    assert_success debit

    refund = @gateway.refund(@amount, debit.authorization, @echeck_options)
    assert_success refund
  end

  # AI-Modifiable: Yes
  def test_failed_void_with_invalid_authorization
    response = @gateway.void('not-a-valid-authorization', @options)
    assert_failure response
  end

  # --- Retrieve -------------------------------------------------------------

  # AI-Modifiable: Yes
  def test_successful_card_retrieve
    purchase = @gateway.purchase(@amount, @credit_card, @options)
    assert_success purchase

    retrieved = @gateway.retrieve(purchase.authorization, @options)
    assert_success retrieved
  end

  # AI-Modifiable: Yes
  def test_successful_echeck_retrieve
    debit = @gateway.purchase(@amount, @check, @echeck_options)
    assert_success debit

    retrieved = @gateway.retrieve(debit.authorization, @echeck_options)
    assert_not_nil retrieved.params
  end

  # --- Reporting ------------------------------------------------------------

  # AI-Modifiable: Yes
  def test_query_chargebacks
    end_time = Time.now
    start_time = end_time - (60 * 60)
    response = @gateway.query_chargebacks(start_time, end_time)
    assert_not_nil response
  end

  # AI-Modifiable: Yes
  def test_query_returns
    end_time = Time.now
    start_time = end_time - (60 * 60)
    response = @gateway.query_returns(start_time, end_time)
    assert_not_nil response
  end

  # --- Scrubbing ------------------------------------------------------------

  # AI-Modifiable: Yes
  def test_transcript_scrubbing
    transcript = capture_transcript(@gateway) do
      @gateway.purchase(@amount, @credit_card, @options)
    end

    transcript = @gateway.scrub(transcript)

    assert_scrubbed(@credit_card.number, transcript)
    assert_scrubbed(@credit_card.verification_value, transcript)
    assert_scrubbed(@gateway.options[:card_secret_key], transcript)
  end

  # AI-Modifiable: Yes
  def test_echeck_transcript_scrubbing
    transcript = capture_transcript(@gateway) do
      @gateway.purchase(@amount, @check, @echeck_options)
    end

    transcript = @gateway.scrub(transcript)

    assert_scrubbed(@check.routing_number, transcript)
    assert_scrubbed(@check.account_number, transcript)
    assert_scrubbed(@gateway.options[:ach_secret_key], transcript)
  end

  # AI-Modifiable: Yes
  def test_invalid_login
    gateway = PaylianceGateway.new(card_secret_key: 'bogus', ach_secret_key: 'bogus')
    response = gateway.purchase(@amount, @credit_card, @options)
    assert_failure response
  end
end
