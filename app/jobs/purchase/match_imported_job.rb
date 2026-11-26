# Looks for the payment of each shipment read from an uploaded order history. A shipment older
# than Purchase::MATCH_HORIZON_DAYS without one is left unmatched for the user to link by hand,
# since Purchase::MatchPendingJob no longer looks for it.
class Purchase::MatchImportedJob < ApplicationJob
  queue_as :default

  def perform(purchase_ids)
    Purchase.order_export.where(id: purchase_ids, status: :awaiting_payment).find_each do |purchase|
      purchase.with_lock do
        next unless purchase.awaiting_payment?

        purchase.apply_match!
        if purchase.awaiting_payment? && purchase.ordered_on < Date.current - Purchase::MATCH_HORIZON_DAYS
          purchase.update!(status: :unmatched)
        end
      end
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "error",
        message: "Matching an imported purchase failed: #{e.message}",
        source: self.class.name,
        family: purchase.family,
        user: purchase.user,
        metadata: { purchase_id: purchase.id, error_class: e.class.name }
      )
    end
  end
end
