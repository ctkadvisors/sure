require "csv"

# Reads the order history Amazon hands out under Privacy Central's "Request your data" ("Order
# History.csv", formerly Retail.OrderHistory.*.csv) into purchases, one per shipment: Amazon charges the card when
# a shipment leaves, so a shipment's items are what one bank transaction paid for.
class Purchase::AmazonOrderHistory
  MERCHANT = "Amazon".freeze
  MERCHANT_DOMAIN = "amazon.com".freeze
  REQUIRED_HEADERS = [ "Order ID", "Order Date", "Product Name", "Total Owed" ].freeze
  # Exports since February 2026 rename these columns; read both under the older names.
  RENAMED_HEADERS = {
    "Total Amount" => "Total Owed",
    "Original Quantity" => "Quantity",
    "Payment Method Type" => "Payment Instrument Type",
    "Gift Recipient Contact" => "Gift Recipient Contact Details"
  }.freeze
  MAX_FILES = 10
  CARD_PATTERN = /visa|master\s*card|amex|american express|discover|jcb|diners|credit|debit/i
  # Gift card balance, points or rewards pay part of an order without a bank charge.
  NON_BANK_PATTERN = /gift|points|reward|promotion/i

  InvalidFile = Class.new(StandardError)
  Result = Data.define(:created, :skipped)

  def self.import!(user:, files:)
    new(user:, files:).import!
  end

  def initialize(user:, files:)
    @user = user
    @family = user.family
    @files = Array(files)
  end

  # @return [Result] how many shipments became purchases, and how many were already there
  def import!
    raise InvalidFile, I18n.t("purchase_imports.errors.no_file") if files.empty?
    raise InvalidFile, I18n.t("purchase_imports.errors.too_many_files", count: MAX_FILES) if files.size > MAX_FILES

    shipments = rows.reject { cancelled?(_1) }.group_by { |row| [ row["Order ID"].to_s.strip, charged_on(row) ] }
    created = []
    skipped = 0

    Purchase.transaction do
      # Two uploads of the same file at once must not both pass the duplicate check.
      family.lock!
      shipments.each do |(order_id, date), items|
        next skipped += 1 if order_id.blank? || date.nil? || already_imported?(order_id, date)

        created << create_purchase(order_id, date, items)
      end
    end

    Purchase::MatchImportedJob.perform_later(created.map(&:id)) if created.any?
    Result.new(created: created.size, skipped:)
  end

  private
    attr_reader :user, :family, :files

    def rows
      files.flat_map do |file|
        raise InvalidFile, I18n.t("purchase_imports.errors.too_large") if file.size > Import.max_csv_size

        text = file.read.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete_prefix("﻿")
        table = CSV.parse(text, headers: true)
        missing = REQUIRED_HEADERS - table.headers.compact.map { header(_1) }
        raise InvalidFile, I18n.t("purchase_imports.errors.not_order_history", columns: missing.join(", ")) if missing.any?

        table.map { |row| row.to_h.transform_keys { header(_1) } }
      rescue CSV::MalformedCSVError
        raise InvalidFile, I18n.t("purchase_imports.errors.unreadable")
      end
    end

    def header(name)
      name = name.to_s.strip
      RENAMED_HEADERS.fetch(name, name)
    end

    def cancelled?(row)
      [ row["Order Status"], row["Shipment Status"] ].any? { _1.to_s.match?(/cancel/i) }
    end

    # The ship date, when the card was charged; the order date for what hasn't shipped.
    def charged_on(row)
      date(row["Ship Date"]) || date(row["Order Date"])
    end

    # An emailed order is the whole order, so its shipments aren't imported again.
    def already_imported?(order_id, date)
      scope = family.purchases.where("lower(order_number) = lower(?)", order_id).where.not(status: %w[rejected failed])
      scope.email.exists? || scope.order_export.where(ordered_on: date).exists?
    end

    def create_purchase(order_id, date, items)
      total = sum(items.map { amount(_1["Total Owed"]) })
      purchase = family.purchases.create!(
        user:,
        source: :order_export,
        status: :awaiting_payment,
        merchant: MERCHANT,
        merchant_domain: MERCHANT_DOMAIN,
        order_number: order_id,
        ordered_on: date,
        total:,
        currency: items.filter_map { _1["Currency"].to_s.strip.upcase.presence }.first || family.currency,
        shipping_cost: sum(items.map { amount(_1["Shipping Charge"]) }),
        payment_method: payment_method(items)
      )
      items.each_with_index do |item, position|
        purchase.items.create!(
          name: item["Product Name"].to_s.strip.presence || "?",
          quantity: amount(item["Quantity"]),
          unit_price: amount(item["Unit Price"]),
          amount: amount(item["Total Owed"]),
          position:
        )
      end
      purchase.flag!(:missing_total) if total.nil?
      purchase
    end

    def payment_method(items)
      instruments = items.map { _1["Payment Instrument Type"].to_s }.join(" ")
      return "other" if instruments.match?(NON_BANK_PATTERN)

      instruments.match?(CARD_PATTERN) ? "card" : "unknown"
    end

    def sum(amounts)
      present = amounts.compact
      present.sum if present.any?
    end

    # "$1,234.56", "1234.56" or "Not Available".
    def amount(value)
      cleaned = value.to_s.gsub(/[^\d.\-]/, "")
      BigDecimal(cleaned) if cleaned.match?(/\d/)
    rescue ArgumentError
      nil
    end

    # ISO 8601 timestamps in UTC, read in the family's time zone so a late-evening order isn't
    # dated the day after its card charge; older exports use MM/DD/YYYY.
    def date(value)
      value = value.to_s.strip
      if value.match?(%r{\A\d{1,2}/\d{1,2}/\d{4}\z})
        Date.strptime(value, "%m/%d/%Y")
      elsif value.match?(/\A\d{4}-\d{2}-\d{2}T/)
        Time.iso8601(value).in_time_zone(family.timezone.presence || "UTC").to_date
      elsif value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        Date.iso8601(value)
      end
    rescue ArgumentError
      nil
    end
end
