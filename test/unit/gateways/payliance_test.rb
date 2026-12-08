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
end
