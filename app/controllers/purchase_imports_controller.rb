# Uploads a shop's order history export, which becomes purchases linked to the transactions
# that paid for them.
class PurchaseImportsController < ApplicationController
  before_action :require_preview_features!

  def new
  end

  def create
    files = Array(params.dig(:purchase_import, :files)).select { |file| file.respond_to?(:read) }
    result = Purchase::AmazonOrderHistory.import!(user: Current.user, files:)

    redirect_to purchases_path, notice: t(".success", created: result.created, skipped: result.skipped)
  rescue Purchase::AmazonOrderHistory::InvalidFile => e
    @error = e.message
    render :new, status: :unprocessable_entity
  end
end
