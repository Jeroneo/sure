# Processes Coinbase account data to create/update Holdings records.
# Each Coinbase wallet is a single holding of one cryptocurrency.
class CoinbaseAccount::HoldingsProcessor
  Mark = Data.define(:binding, :price, :amount, :stored_quote)

  def initialize(coinbase_account, account: nil, link_id: nil, mark: nil, locked: false)
    @coinbase_account, @account, @link_id, @mark, @locked = coinbase_account, account, link_id, mark, locked
  end

  # Read-only preflight. Do not take a holding, account, or item lock here.
  def prepare_mark(provider, governed:)
    binding = mark_binding
    return Mark.new(binding, 0.to_d, 0.to_d, nil) if quantity.zero?

    native = positive_decimal(native_amount)
    return Mark.new(binding, native / quantity, native, nil) if native && quantity.positive?

    quote = stored_quote
    return Mark.new(binding, quote.price, (quantity * quote.price).round(2), quote.attributes) if quote

    provider = provider.call if provider.respond_to?(:call)
    spot = provider&.get_spot_price("#{crypto_code}-#{native_currency}")
    if spot.is_a?(Hash) && spot.fetch("base", crypto_code) == crypto_code && spot.fetch("currency", native_currency) == native_currency
      price = positive_decimal(spot["amount"])
    end
    if !price && governed
      raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase current holding valuation unavailable"
    end
    price ||= 0.to_d
    Mark.new(binding, price, (quantity * price).round(2), nil)
  end

  def validate_prepared_mark!
    quote = Security::Price.lock.find_by(id: @mark.stored_quote.fetch("id")) if @mark.stored_quote
    unless @mark.binding == mark_binding && (!@mark.stored_quote || quote&.attributes == @mark.stored_quote)
      raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase staged valuation inputs changed; refresh again"
    end
  end

  # The setup controller also calls this entrypoint. It must not bypass the
  # same ownership, roster and mark preflight as normal account processing.
  def process
    return CoinbaseAccount::Processor.new(coinbase_account).process unless @mark

    validate_prepared_mark!
    return if quantity.zero? && !previous_holding

    security = provider_security
    current_price = @mark.price
    amount = @mark.amount

    Rails.logger.info(
      "CoinbaseAccount::HoldingsProcessor - Importing holding for #{coinbase_account.id}: " \
      "#{quantity} #{crypto_code} @ #{current_price} = #{amount} #{native_currency}"
    )

    # Import the holding using the adapter
    # Use native currency from Coinbase (USD, EUR, GBP, etc.)
    holding = import_adapter.import_holding(
      security: security,
      quantity: quantity,
      amount: amount,
      currency: native_currency,
      date: @mark.binding.first,
      price: current_price,
      cost_basis: nil, # Coinbase doesn't provide cost basis in basic API
      external_id: "coinbase_#{coinbase_account.account_id}_#{@mark.binding.first}",
      account_provider_id: @link_id,
      source: "coinbase",
      delete_future_holdings: false
    )

    Rails.logger.info(
      "CoinbaseAccount::HoldingsProcessor - Saved holding id=#{holding.id} " \
      "security=#{holding.security_id} qty=#{holding.qty}"
    )

    holding
  end

  def native_currency
    @native_currency ||= native_balance&.fetch("currency", nil) || account.currency
  end

  def provider_security
    @provider_security ||= previous_holding&.provider_security || previous_holding&.security || resolve_security
  end

  def effective_security
    previous_holding&.security || provider_security
  end

  def existing_current!(id)
    holding = previous_holding
    unless holding&.id == id && holding.currency == account.currency
      raise CoinbaseAccount::ActivityWriter::Conflict, "Requested Coinbase holding is not the current native snapshot"
    end
    holding
  end

  private

    attr_reader :coinbase_account, :account

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def quantity
      @quantity ||= (coinbase_account.current_balance || 0).to_d
    end

    def crypto_code
      @crypto_code ||= coinbase_account.currency.to_s.upcase
    end

    def previous_holding
      return @previous_holding if defined?(@previous_holding)

      scope = account.holdings.where(account_provider_id: @link_id)
        .where("date <= ?", observation_date).where("external_id LIKE ?", "coinbase\\_#{ActiveRecord::Base.sanitize_sql_like(coinbase_account.account_id)}\\_%")
        .order(date: :desc, id: :asc)
      @previous_holding = (@locked ? scope.lock : scope).first
    end

    def ticker
      crypto_code.include?(":") ? crypto_code : "CRYPTO:#{crypto_code}"
    end

    def mapped_security
      Security.find_by(ticker: "#{crypto_code}#{native_currency}", exchange_operating_mic: "BNCX") ||
        Security.find_by(ticker: ticker, exchange_operating_mic: "XCBS")
    end

    def resolve_security
      mapped_security || Security.find_or_create_by!(ticker: ticker, exchange_operating_mic: "XCBS") do |security|
        security.offline = true
        security.name = crypto_name
      end
    end

    def crypto_name
      # Try to get the full name from institution_metadata
      coinbase_account.institution_metadata&.dig("crypto_name") ||
        coinbase_account.raw_payload&.dig("currency", "name") ||
        crypto_code
    end

    def native_balance
      return if Array(coinbase_account.raw_transactions_payload&.fetch("source_wallets", nil)).many?

      coinbase_account.raw_payload&.fetch("native_balance", nil)
    end

    def native_amount
      native_balance&.fetch("amount", nil)
    end

    def positive_decimal(value)
      number = BigDecimal(value.to_s, exception: false)
      number if number&.finite? && number.positive?
    end

    def mark_security
      previous_holding&.security || mapped_security
    end

    def mark_binding
      [ observation_date, account.id, @link_id, coinbase_account.account_id, crypto_code, native_currency, quantity, native_amount,
        previous_holding&.id, previous_holding&.provider_security_id, mark_security&.id ]
    end

    def stored_quote
      mark_security&.prices&.find_by(date: observation_date, currency: native_currency, provisional: false)&.then do |quote|
        quote if positive_decimal(quote.price)
      end
    end

    # The receipt-day bucket is not a provider as-of timestamp. Use the
    # closed-history UTC boundary only for the governed assets.
    def observation_date
      CoinbaseItem::Importer::HISTORY_CURRENCIES.include?(crypto_code) ? Time.current.utc.to_date : Date.current
    end
end
