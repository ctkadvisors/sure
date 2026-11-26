require "test_helper"

class PurchaseImportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "needs preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get new_purchase_import_url

    assert_redirected_to root_path
  end

  test "the purchases page links to the import" do
    get purchases_url

    assert_select "a[href='#{new_purchase_import_path}']"
  end

  test "uploading an order history creates purchases" do
    assert_difference -> { @user.family.purchases.order_export.count }, 3 do
      post purchase_imports_url, params: { purchase_import: { files: [ fixture_file_upload("purchase_imports/amazon_order_history.csv", "text/csv") ] } }
    end

    assert_redirected_to purchases_path
  end

  test "a file that isn't an order history shows the error" do
    file = Rack::Test::UploadedFile.new(StringIO.new("Date,Amount\n"), "text/csv", original_filename: "bank.csv")

    assert_no_difference -> { Purchase.count } do
      post purchase_imports_url, params: { purchase_import: { files: [ file ] } }
    end

    assert_response :unprocessable_entity
    assert_includes response.body, "Order ID"
  end
end
