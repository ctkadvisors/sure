require "test_helper"

class Purchase::AmazonOrderHistoryTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.update!(timezone: "America/New_York")
  end

  test "each shipment becomes a purchase with its items, cancelled orders are left out" do
    result = import

    assert_equal 3, result.created
    assert_equal 0, result.skipped

    first = @family.purchases.order_export.find_by!(order_number: "112-0000001-0000001", ordered_on: Date.new(2026, 11, 10))
    assert_equal "Amazon", first.merchant
    assert_equal BigDecimal("30.23"), first.total
    assert_equal "USD", first.currency
    assert first.paid_by_card?
    assert first.awaiting_payment?
    assert_nil first.match_deadline_on
    assert_equal [ "HEPA filter", "Travel mug" ], first.items.map(&:name)
    assert_equal [ BigDecimal("21.59"), BigDecimal("8.64") ], first.items.map(&:amount)

    second = @family.purchases.order_export.find_by!(order_number: "112-0000001-0000001", ordered_on: Date.new(2026, 11, 13))
    assert_equal BigDecimal("5.40"), second.total
    assert_equal BigDecimal("2"), second.items.first.quantity

    assert_not @family.purchases.exists?(order_number: "112-0000003-0000003")
  end

  test "an order paid partly with a gift card is not treated as a card payment" do
    import

    assert @family.purchases.find_by!(order_number: "112-0000002-0000002").paid_by_other?
  end

  test "a late-evening charge keeps the family's local date" do
    csv = <<~CSV
      Order ID,Order Date,Product Name,Total Owed,Ship Date
      112-0000010-0000010,2026-11-11T01:00:00Z,Lamp,10.00,2026-11-11T02:00:00Z
    CSV

    Purchase::AmazonOrderHistory.import!(user: @user, files: [ StringIO.new(csv) ])

    assert_equal Date.new(2026, 11, 10), @family.purchases.find_by!(order_number: "112-0000010-0000010").ordered_on
  end

  test "reads exports with the column names Amazon uses since February 2026" do
    csv = <<~CSV
      ASIN,Billing Address,Currency,Item Serial Number,Order Date,Order ID,Order Status,Original Quantity,Payment Method Type,Product Name,Ship Date,Shipment Status,Total Amount,Unit Price
      B000000009,Not Available,USD,Not Available,2026-11-14T15:00:00Z,112-0000020-0000020,Closed,3,Visa - 1234,Notebook,2026-11-15T15:00:00Z,Shipped,6.48,2.00
    CSV

    Purchase::AmazonOrderHistory.import!(user: @user, files: [ StringIO.new(csv) ])

    purchase = @family.purchases.find_by!(order_number: "112-0000020-0000020")
    assert_equal BigDecimal("6.48"), purchase.total
    assert purchase.paid_by_card?
    assert_equal BigDecimal("3"), purchase.items.first.quantity
  end

  test "importing the same file again skips what is already there" do
    import
    result = import

    assert_equal 0, result.created
    assert_equal 3, result.skipped
  end

  test "an order already read from its email is not imported again" do
    Purchase.create!(family: @family, user: @user, source: :email, status: :matched, merchant: "Amazon.com",
                     order_number: "112-0000002-0000002", ordered_on: Date.new(2026, 11, 11), total: 54, currency: "USD")

    assert_equal 2, import.created
  end

  test "queues matching for the new purchases" do
    assert_enqueued_with(job: Purchase::MatchImportedJob) { import }
  end

  test "a file without the order history columns is refused" do
    error = assert_raises(Purchase::AmazonOrderHistory::InvalidFile) do
      Purchase::AmazonOrderHistory.import!(user: @user, files: [ StringIO.new("Date,Amount\n2026-11-01,5\n") ])
    end

    assert_match "Order ID", error.message
  end

  test "no file is refused" do
    assert_raises(Purchase::AmazonOrderHistory::InvalidFile) do
      Purchase::AmazonOrderHistory.import!(user: @user, files: [])
    end
  end

  test "older exports with MM/DD/YYYY dates and dollar amounts are read" do
    csv = <<~CSV
      Order ID,Order Date,Product Name,Quantity,Total Owed,Payment Instrument Type,Ship Date
      111-0000009-0000009,03/04/2025,Notebook,1,"$1,204.50",Mastercard - 9876,03/05/2025
    CSV

    Purchase::AmazonOrderHistory.import!(user: @user, files: [ StringIO.new(csv) ])

    purchase = @family.purchases.find_by!(order_number: "111-0000009-0000009")
    assert_equal Date.new(2025, 3, 5), purchase.ordered_on
    assert_equal BigDecimal("1204.50"), purchase.total
    assert_equal @family.currency, purchase.currency
  end

  test "the matching job links the card payment of a shipment" do
    import
    purchase = @family.purchases.find_by!(order_number: "112-0000001-0000001", ordered_on: Date.new(2026, 11, 10))
    entry = create_transaction(account: accounts(:depository), date: Date.new(2026, 11, 11), amount: BigDecimal("30.23"), currency: "USD", name: "AMAZON MKTPL")

    travel_to Date.new(2026, 11, 20) do
      Purchase::MatchImportedJob.perform_now([ purchase.id ])
    end

    assert purchase.reload.matched?
    assert_equal entry.entryable, purchase.linked_transaction
  end

  test "the matching job leaves an old shipment without a payment unmatched" do
    import
    purchase = @family.purchases.find_by!(order_number: "112-0000001-0000001", ordered_on: Date.new(2026, 11, 13))

    travel_to Date.new(2027, 6, 1) do
      Purchase::MatchImportedJob.perform_now([ purchase.id ])
    end

    assert purchase.reload.unmatched?
  end

  private
    def import
      Purchase::AmazonOrderHistory.import!(user: @user, files: [ file_fixture("purchase_imports/amazon_order_history.csv").open ])
    end
end
