class TradeRepublicItemsController < ApplicationController
  before_action :set_trade_republic_item, only: [ :show, :update, :destroy, :sync, :repair, :setup_accounts, :complete_account_setup, :initiate_login, :complete_login, :poll_login, :initiate_qr_login, :poll_qr_login, :cancel_qr_login ]
  before_action :require_admin!, only: [ :show, :create, :select_accounts, :select_existing_account, :link_existing_account, :update, :destroy, :sync, :repair, :setup_accounts, :complete_account_setup, :initiate_login, :complete_login, :poll_login, :initiate_qr_login, :poll_qr_login, :cancel_qr_login ]

  def show
    redirect_to settings_providers_path(anchor: "trade-republic")
  end

  def create
    qr_login_requested = params[:login_method] == "qr" || params.dig(:trade_republic_item, :login_method) == "qr"
    @trade_republic_item = Current.family.trade_republic_items.build(trade_republic_item_params)
    login_pin = @trade_republic_item.pin
    @trade_republic_item.name ||= t("trade_republic_items.defaults.name")
    @trade_republic_item.currency ||= Current.family.currency
    @trade_republic_item.status = :requires_update if qr_login_requested

    if !qr_login_requested && login_pin.blank?
      render_panel_error(t("trade_republic_items.initiate_login.pin_required"))
      return
    end

    if @trade_republic_item.save
      if qr_login_requested
        initiate_qr_login_for(@trade_republic_item)
      else
        initiate_login_for(@trade_republic_item, pin: login_pin)
      end

      if turbo_panel_request?
        if @error_message.present?
          flash.now[:alert] = @error_message
        else
          flash.now[:notice] = t(".success")
        end
        render turbo_stream: [
          turbo_stream.replace(
            "trade-republic-providers-panel",
            partial: "settings/providers/trade_republic_panel",
            locals: {
              qr_code_svg: @qr_code_svg,
              qr_login_auto_poll_item: (@trade_republic_item if qr_login_requested && @error_message.blank?)
            }
          ),
          *flash_notification_stream_items
        ]
      elsif @error_message.present?
        redirect_to settings_providers_path(anchor: "trade-republic"), alert: @error_message, status: :see_other
      else
        redirect_to accounts_path, **redirect_flash_options(t(".success")), status: :see_other
      end
    else
      render_panel_error(@trade_republic_item.errors.full_messages.join(", "))
    end
  end

  # Step 1 of authentication: starts a Trade Republic web login and stores the
  # in-flight login state (encrypted) on the item. The user then confirms via
  # push notification or authenticator code; no web request blocks on that.
  def initiate_login
    credentials = params[:trade_republic_item]
    pin = credentials.permit(:pin)[:pin] if credentials.is_a?(ActionController::Parameters)
    generation = @trade_republic_item.capture_auth_generation
    provider = @trade_republic_item.trade_republic_provider(pin: pin)
    unless provider
      redirect_to settings_providers_path, alert: t(".not_configured"), status: :see_other
      return
    end

    if pin.blank?
      if @trade_republic_item.pending_login_state.present? && @trade_republic_item.login_stage.in?([ nil, "expired" ])
        update_if_auth_current!(generation, pending_login_state: nil)
      end
      return render_login_panel(alert: t(".pin_required")) if turbo_panel_request?

      respond_to do |format|
        format.html { redirect_to settings_providers_path(anchor: "trade-republic"), alert: t(".pin_required"), status: :see_other }
        format.json { render json: { error: t(".pin_required") }, status: :unprocessable_entity }
      end
      return
    end

    result = provider.initiate_login
    save_pending_challenge!(@trade_republic_item, generation, result["pending_login_b64"])

    respond_to do |format|
      format.html { redirect_to settings_providers_path(anchor: "trade-republic"), notice: t(".verification_required", method: result["method"]) }
      format.json { head :ok }
    end
  rescue Provider::TradeRepublicClient::Error => e
    redirect_to settings_providers_path(anchor: "trade-republic"), alert: e.message, status: :see_other
  end

  # Step 2 of authentication: completes the started login. For push accounts
  # this is retried until Trade Republic reports CONFIRMED (status "pending");
  # authenticator accounts submit their code here. Success replaces the stored
  # session blob and clears the pending login state.
  def complete_login
    continuation = capture_login_continuation(:code)
    return render_superseded_web_login unless continuation

    provider = @trade_republic_item.trade_republic_provider
    pending = @trade_republic_item.pending_login_state
    unless provider && pending.present?
      redirect_to settings_providers_path(anchor: "trade-republic"), alert: t(".no_pending_login"), status: :see_other
      return
    end

    result = provider.complete_login(pending_login_b64: pending, code: trade_republic_login_params[:code])
    if result.data["status"] == "pending"
      return render_superseded_web_login unless save_login_progress!(continuation, result.data["pending_login_b64"])

      if turbo_panel_request?
        render_login_panel(notice: t(".approval_pending"))
      else
        redirect_to settings_providers_path(anchor: "trade-republic"), notice: t(".approval_pending")
      end
    else
      case accept_login_result!(continuation, result)
      when :superseded then render_superseded_web_login
      when :duplicate then render_web_login_error(t("trade_republic_items.duplicate_connection"), whole_panel: true)
      else
        if turbo_panel_request?
          render_login_panel(success: true)
        else
          redirect_to settings_providers_path(anchor: "trade-republic"), notice: t(".success")
        end
      end
    end
  rescue Provider::TradeRepublicClient::LoginExpired, Provider::TradeRepublicClient::AuthenticationRequired
    return render_superseded_web_login unless update_login_continuation!(continuation, pending_login_state: nil)

    redirect_to settings_providers_path(anchor: "trade-republic"), alert: t(".login_expired"), status: :see_other
  rescue TradeRepublicItem::AccountIdentityMismatch => e
    return render_superseded_web_login unless with_login_continuation(continuation) { }

    render_web_login_error(e.message)
  rescue Provider::TradeRepublicClient::Error => e
    return render_superseded_web_login unless with_login_continuation(continuation) { }

    redirect_to settings_providers_path(anchor: "trade-republic"), alert: e.message, status: :see_other
  end

  # Push approvals are asynchronous. The browser polls this endpoint while
  # the user approves the login in the Trade Republic app (maximum two minutes).
  def poll_login
    continuation = capture_login_continuation(:approval)
    return render_superseded_push_login(continuation) unless continuation

    provider = @trade_republic_item.trade_republic_provider
    pending = @trade_republic_item.pending_login_state
    unless provider && pending.present?
      return render_login_panel(alert: t(".no_pending_login"))
    end

    result = provider.complete_login(pending_login_b64: pending)
    if result.data["status"] == "pending"
      return render_superseded_push_login(continuation) unless save_login_progress!(continuation, result.data["pending_login_b64"])

      login_poll_response(:no_content) { render_login_panel }
    else
      case accept_login_result!(continuation, result)
      when :superseded then render_superseded_push_login(continuation)
      when :duplicate then render_login_panel(alert: t("trade_republic_items.duplicate_connection"), whole_panel: true)
      else
        render_login_panel(success: true)
      end
    end
  rescue Provider::TradeRepublicClient::LoginExpired, Provider::TradeRepublicClient::AuthenticationRequired
    return render_superseded_push_login(continuation) unless update_login_continuation!(continuation, pending_login_state: nil)

    render_login_panel(alert: t(".login_expired"))
  rescue TradeRepublicItem::AccountIdentityMismatch => e
    return render_superseded_push_login(continuation) unless with_login_continuation(continuation) { }

    flash[:alert] = e.message
    login_poll_response(:unprocessable_entity) { render_login_panel(alert: e.message) }
  rescue Provider::TradeRepublicClient::RateLimited => e
    return render_superseded_push_login(continuation) unless with_login_continuation(continuation) { }

    capture_login_poll_error(e, login: "push", retryable: true)
    login_poll_response(:too_many_requests) { render_login_panel(alert: e.message) }
  rescue Provider::TradeRepublicClient::Timeout,
         Provider::TradeRepublicClient::TransientProviderError => e
    return render_superseded_push_login(continuation) unless with_login_continuation(continuation) { }

    capture_login_poll_error(e, login: "push", retryable: true)
    login_poll_response(:service_unavailable) { render_login_panel(alert: e.message) }
  rescue Provider::TradeRepublicClient::Error => e
    return render_superseded_push_login(continuation) unless update_login_continuation!(continuation, pending_login_state: nil)

    capture_login_poll_error(e, login: "push", retryable: false)
    render_login_panel(alert: e.message)
  end

  def initiate_qr_login
    generation = @trade_republic_item.capture_auth_generation
    provider = @trade_republic_item.trade_republic_provider
    raise Provider::TradeRepublicClient::ConfigurationError, t(".not_configured") unless provider

    result = provider.initiate_qr_login
    save_pending_challenge!(@trade_republic_item, generation, result.data.fetch("pending_login_b64"))
    response_data = result.data.except("pending_login_b64")
    response_data["challenge_ref"] = @trade_republic_item.qr_challenge_ref
    response_data["qr_code_svg"] = view_context.generate_mfa_qr_code(result.data["qr_code_payload"]) if result.data["qr_code_payload"].present?
    render json: response_data, status: :accepted
  rescue TradeRepublicItem::SupersededAuthentication
    render_superseded_qr_login
  rescue Provider::TradeRepublicClient::Error => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def poll_qr_login
    continuation = capture_login_continuation(:qr)
    return render_superseded_qr_login unless continuation

    provider = @trade_republic_item.trade_republic_provider
    pending = @trade_republic_item.pending_login_state
    raise Provider::TradeRepublicClient::InvalidChallenge, t(".no_pending_login") if provider.blank? || pending.blank?

    result = provider.poll_qr_login(pending_login_b64: pending)
    if result.data["status"] == "pending"
      return render_superseded_qr_login unless save_login_progress!(continuation, result.data.fetch("pending_login_b64"))

      response_data = result.data.except("pending_login_b64")
      response_data["qr_code_svg"] = view_context.generate_mfa_qr_code(result.data["qr_code_payload"]) if result.data["qr_code_payload"].present?
      render json: response_data
    elsif result.data["status"] == "ok"
      case accept_login_result!(continuation, result)
      when :superseded then render_superseded_qr_login
      when :duplicate
        flash[:alert] = t("trade_republic_items.duplicate_connection")
        render json: { status: "duplicate_connection", error: flash[:alert] }
      when :accepted
        flash[:notice] = t(".success")
        render json: result.data.except("session_txt", "pending_login_b64")
      end
    else
      return render_superseded_qr_login unless with_login_continuation(continuation) { }

      raise Provider::TradeRepublicClient::MalformedResponse, "Invalid Trade Republic QR login status"
    end
  rescue Provider::TradeRepublicClient::LoginExpired, Provider::TradeRepublicClient::AuthenticationRequired => e
    return render_superseded_qr_login unless update_login_continuation!(continuation, pending_login_state: nil)

    render json: { error: e.message }, status: :unprocessable_entity
  rescue TradeRepublicItem::AccountIdentityMismatch => e
    return render_superseded_qr_login unless with_login_continuation(continuation) { }

    render json: { error: e.message, retryable: false }, status: :unprocessable_entity
  rescue Provider::TradeRepublicClient::RateLimited => e
    render_qr_login_error(e, continuation: continuation, status: :too_many_requests, retryable: true)
  rescue Provider::TradeRepublicClient::Timeout,
         Provider::TradeRepublicClient::TransientProviderError => e
    render_qr_login_error(e, continuation: continuation, status: :service_unavailable, retryable: true)
  rescue Provider::TradeRepublicClient::Error => e
    render_qr_login_error(e, continuation: continuation)
  end

  def cancel_qr_login
    # Check the caller's challenge and clear it under one lock. Poll rotations
    # of that challenge can land before the lock, but cannot write after cancel.
    cancelled = @trade_republic_item.with_lock do
      next false if @trade_republic_item.scheduled_for_deletion? || !matches_login_challenge_ref?(:qr, params[:challenge_ref])

      @trade_republic_item.update!(pending_login_state: nil)
    end
    return render_superseded_qr_login unless cancelled

    respond_to do |format|
      format.turbo_stream { render turbo_stream: replace_card_stream }
      format.json { render json: { status: "cancelled" } }
    end
  end

  def update
    attrs = trade_republic_item_params.to_h
    # The form leaves the phone number blank to keep the current one.
    attrs.delete("phone_number") if attrs["phone_number"].blank?
    login_pin = attrs["pin"]
    reauthentication_required = reauthentication_needed?(attrs)

    if reauthentication_required && login_pin.blank?
      render_panel_error(t(".pin_required"))
      return
    end

    updated = if reauthentication_required
      initiate_login_for(@trade_republic_item, pin: login_pin, attrs: attrs.except("pin"))
    else
      @trade_republic_item.update(attrs.except("pin"))
    end
    if updated

      if turbo_panel_request?
        if @error_message.present?
          flash.now[:alert] = @error_message
        else
          flash.now[:notice] = t(".success")
        end
        render turbo_stream: [
          replace_card_stream,
          *flash_notification_stream_items
        ]
      elsif @error_message.present?
        redirect_to settings_providers_path(anchor: "trade-republic"), alert: @error_message, status: :see_other
      else
        redirect_to accounts_path, **redirect_flash_options(t(".success")), status: :see_other
      end
    else
      render_panel_error(@trade_republic_item.errors.full_messages.join(", "))
    end
  end

  def destroy
    unlink_results = @trade_republic_item.unlink_all!(dry_run: false)
    if unlink_results.any? { |result| result[:error].present? }
      redirect_to settings_providers_path, alert: t(".unlink_failed"), status: :see_other
      return
    end

    @trade_republic_item.destroy_later
    redirect_to settings_providers_path, notice: t(".success"), status: :see_other
  end

  def sync
    unless @trade_republic_item.ready_for_sync?
      message = t("trade_republic_items.sync.errors.reauthentication_required")
      return render_login_panel(alert: message) if provider_panel_form? && turbo_panel_request?

      return respond_to do |format|
        format.html { redirect_back_or_to accounts_path, alert: message, status: :see_other }
        format.json { render json: { error: message }, status: :unprocessable_entity }
      end
    end

    syncing = @trade_republic_item.syncing?
    @trade_republic_item.sync_later unless syncing
    if provider_panel_form? && turbo_panel_request?
      # Only this card, as the login steps do, so the other cards keep their state.
      return render_login_panel(notice: t("settings.providers.sync_provider_in_progress"))
    end

    respond_to do |format|
      format.html { redirect_back_or_to accounts_path }
      format.json { head :ok }
    end
  end

  def repair
    if @trade_republic_item.trade_republic_accounts.any?(&:positions_valued?)
      if TradeRepublicRepairJob.perform_later(@trade_republic_item)
        redirect_back_or_to accounts_path, notice: t(".scheduled"), status: :see_other
      else
        redirect_back_or_to accounts_path, alert: t(".scheduling_failed"), status: :see_other
      end
    else
      redirect_back_or_to accounts_path, alert: t(".unavailable"), status: :see_other
    end
  end

  def select_accounts
    item = current_trade_republic_item
    unless item
      frame_redirect_to settings_providers_path, alert: t(".not_configured")
      return
    end

    redirect_to setup_accounts_trade_republic_item_path(item)
  end

  def select_existing_account
    @account = Current.family.accounts.find(params[:account_id])
    @available_trade_republic_accounts = Current.family.trade_republic_items
      .active
      .includes(trade_republic_accounts: { account_provider: :account })
      .flat_map(&:trade_republic_accounts)
      .select { |tr_account| tr_account.account_provider.nil? && tr_account.linkable_to?(@account) }
      .sort_by { |tr_account| tr_account.updated_at || tr_account.created_at }
      .reverse

    render :select_existing_account, layout: false
  end

  def link_existing_account
    account = Current.family.accounts.find_by(id: params[:account_id])
    item = Current.family.trade_republic_items.active.joins(:trade_republic_accounts)
                  .where(trade_republic_accounts: { id: params[:trade_republic_account_id] })
                  .first
    tr_account = item&.trade_republic_accounts&.find_by(id: params[:trade_republic_account_id])

    if account.blank? || tr_account.blank?
      redirect_to settings_providers_path, alert: t(".not_found")
      return
    end

    account.with_lock do
      unless tr_account.linkable_to?(account) && account.unlinked? && !account.disabled? && !account.pending_deletion?
        return redirect_to account_path(account), alert: t(".only_manual_investment")
      end

      with_trade_republic_link_lock(tr_account) do |portfolio|
        if tr_account.current_account.present?
          return redirect_to account_path(account), alert: t(".already_linked")
        end
        if tr_account.crypto_split_blocked?(portfolio)
          return redirect_to account_path(account), alert: t("trade_republic_items.setup_feedback.crypto_split_blocked"), status: :see_other
        end

        raise ActiveRecord::RecordNotSaved, "Failed to create AccountProvider link" unless tr_account.ensure_account_provider!(account)
      end
    end

    alerts = [ refresh_linked_positions(tr_account.reload), schedule_setup_sync(tr_account.trade_republic_item) ].compact
    redirect_to account_path(account), notice: t(".success"), alert: alerts.join(" ").presence, status: :see_other
  rescue => e
    DebugLogEntry.capture(
      category: "sync",
      level: "error",
      message: "Failed to link existing Trade Republic account: #{e.class} - #{e.message}",
      source: "trade_republic",
      family: Current.family,
      provider_key: "trade_republic"
    )
    redirect_to settings_providers_path, alert: t(".failed"), status: :see_other
  end

  def setup_accounts
    @trade_republic_accounts = @trade_republic_item.trade_republic_accounts.includes(account_provider: :account)
    @linked_accounts = @trade_republic_accounts.select { |a| a.current_account.present? }
    @unlinked_accounts = @trade_republic_accounts.reject { |a| a.current_account.present? }

    no_accounts = @linked_accounts.blank? && @unlinked_accounts.blank?
    latest_sync = @trade_republic_item.syncs.ordered.first
    should_sync = latest_sync.nil? || !latest_sync.completed?

    if no_accounts && !@trade_republic_item.syncing? && should_sync && @trade_republic_item.ready_for_sync?
      @trade_republic_item.sync_later
    end

    linkable_accounts = Current.family.accounts
      .visible
      .where(accountable_type: %w[Investment Depository Crypto])
      .left_joins(:account_providers)
      .where(account_providers: { id: nil })
      .where(plaid_account_id: nil, simplefin_account_id: nil)
      .includes(:accountable)
      .order(:name)
      .to_a
    @linkable_accounts_by_tr_account = @unlinked_accounts.index_with do |tr_account|
      linkable_accounts.select { |linkable| tr_account.linkable_to?(linkable) }
    end

    @syncing = @trade_republic_item.syncing?
    @waiting_for_sync = no_accounts && @syncing
    @no_accounts_found = no_accounts && !@syncing && @trade_republic_item.last_synced_at.present?
  end

  def complete_account_setup
    selected_accounts = Array(params[:account_ids]).reject(&:blank?)
    created_accounts = []
    failed_accounts = 0
    alerts = []

    selected_accounts.uniq.each do |tr_account_id|
      tr_account = @trade_republic_item.trade_republic_accounts.find_by(id: tr_account_id)
      next unless tr_account

      account = nil
      begin
        with_trade_republic_link_lock(tr_account) do |portfolio|
          next if tr_account.current_account.present?
          if tr_account.crypto_split_blocked?(portfolio)
            alerts << t("trade_republic_items.setup_feedback.crypto_split_blocked")
            next
          end

          account = Account.create_from_trade_republic_account(tr_account)
          provider = tr_account.ensure_account_provider!(account)
          raise ActiveRecord::RecordNotSaved, "Failed to link Trade Republic account" unless provider
        end
      rescue => e
        failed_accounts += 1
        capture_setup_sync_error("creating an account", tr_account.id, e)
        next
      end
      next unless account

      created_accounts << account
      alerts << refresh_linked_positions(tr_account.reload)
    end

    @trade_republic_item.update!(pending_account_setup: @trade_republic_item.unlinked_accounts_count.positive?)
    alerts << schedule_setup_sync(@trade_republic_item) if created_accounts.any?
    alerts << t(".partial_failure", count: failed_accounts) if failed_accounts.positive?
    alert = alerts.compact.uniq.join(" ").presence

    if created_accounts.any?
      redirect_to accounts_path, notice: t(".success", count: created_accounts.count), alert: alert, status: :see_other
    elsif selected_accounts.empty?
      redirect_to setup_accounts_trade_republic_item_path(@trade_republic_item), alert: t(".none_selected"), status: :see_other
    else
      redirect_to setup_accounts_trade_republic_item_path(@trade_republic_item), alert: alert || t(".none_created"), status: :see_other
    end
  end

  private

    # The importer and position publisher also lock Portfolio before Crypto.
    def with_trade_republic_link_lock(tr_account)
      portfolio = tr_account.sibling("portfolio") if tr_account.crypto?
      if portfolio
        portfolio.with_lock { tr_account.with_lock { yield portfolio } }
      else
        tr_account.with_lock { yield nil }
      end
    end

    def refresh_linked_positions(tr_account)
      return unless tr_account.positions_valued?

      account = tr_account.usable_account
      publisher = TradeRepublicAccount::BalanceMaterializer.new(account)
      Account::Syncer.new(account).import_trade_republic_market_data(publisher)
      publisher.materialize_balances
      nil
    rescue => e
      capture_setup_sync_error("refreshing positions", tr_account.id, e)
      if !tr_account.trade_republic_item.ready_for_sync? && schedule_local_valuation_retry(tr_account)
        t("trade_republic_items.setup_feedback.local_retry_queued")
      else
        t("trade_republic_items.setup_feedback.valuation_failed")
      end
    end

    def schedule_local_valuation_retry(tr_account)
      return false unless tr_account.reload.local_valuation_retryable?

      tr_account.usable_account.sync_later
    rescue => e
      capture_setup_sync_error("scheduling a valuation retry", tr_account.id, e)
      false
    end

    def schedule_setup_sync(item)
      return t("trade_republic_items.sync.errors.reauthentication_required") unless item.ready_for_sync?

      item.sync_later unless item.syncing?
      nil
    rescue => e
      capture_setup_sync_error("scheduling broker sync", item.id, e)
      t("trade_republic_items.setup_feedback.broker_sync_not_queued")
    end

    def capture_setup_sync_error(action, id, error)
      DebugLogEntry.capture(
        category: "sync", level: "error", source: "trade_republic", family: Current.family, provider_key: "trade_republic",
        message: "Trade Republic setup failed while #{action} for #{id}: #{error.class}"
      )
    end

    def initiate_qr_login_for(item)
      generation = item.capture_auth_generation
      result = item.trade_republic_provider.initiate_qr_login
      save_pending_challenge!(item, generation, result.data.fetch("pending_login_b64"))
      @qr_code_svg = view_context.generate_mfa_qr_code(result.data["qr_code_payload"]) if result.data["qr_code_payload"].present?
    rescue Provider::TradeRepublicClient::Error => e
      @error_message = e.message
    end

    def set_trade_republic_item
      @trade_republic_item = Current.family.trade_republic_items.find(params[:id])
    end

    def current_trade_republic_item
      active_items = Current.family.trade_republic_items.active
      active_items.syncable.ordered.first || active_items.ordered.first
    end

    def trade_republic_item_params
      params.require(:trade_republic_item).permit(:phone_number, :pin, :currency)
    end

    # Credentials changed → the stored session belongs to the old login.
    def reauthentication_needed?(attrs)
      (attrs["phone_number"].present? && attrs["phone_number"] != @trade_republic_item.phone_number) || attrs["pin"].present?
    end

    def initiate_login_for(item, pin: nil, attrs: {})
      generation = item.capture_auth_generation
      item.assign_attributes(attrs)
      begin
        return false unless item.valid?

        provider = item.trade_republic_provider(pin: pin)
      ensure
        item.restore_attributes
      end
      return false unless provider

      result = provider.initiate_login
      save_pending_challenge!(item, generation, result["pending_login_b64"], **attrs)
    rescue Provider::TradeRepublicClient::Error => e
      @error_message = e.message
      DebugLogEntry.capture(
        category: "sync",
        level: "warn",
        message: "Trade Republic login initiation failed for item #{item.id}: #{e.class}",
        source: "trade_republic",
        family: item.family,
        provider_key: "trade_republic"
      )
      true # Render the provider alert instead of validation errors.
    end

    def save_pending_challenge!(item, generation, pending, **attributes)
      if pending.blank?
        raise Provider::TradeRepublicClient::MalformedResponse, "Trade Republic did not return a login challenge."
      end
      saved = item.with_auth_generation(generation) do
        # A pending challenge blocks broker sync, but does not retire the
        # current session. Only a verified same-brokerage login can replace it.
        item.pending_login_state_will_change!
        attributes[:status] = :requires_update unless item.session_configured?
        item.update!(attributes.merge(pending_login_state: pending))
      end
      return true if saved

      raise TradeRepublicItem::SupersededAuthentication, "A newer Trade Republic login or sync changed this connection."
    end

    def redirect_flash_options(success_message)
      @error_message.present? ? { alert: @error_message } : { notice: success_message }
    end

    def trade_republic_login_params
      params.fetch(:trade_republic_login, {}).permit(:code)
    end

    def render_login_panel(alert: nil, notice: nil, success: false, whole_panel: false)
      if success
        return render turbo_stream: [
          turbo_stream.replace("drawer", view_context.turbo_frame_tag("drawer")),
          turbo_stream.replace(
            "modal",
            render_to_string(partial: "trade_republic_items/connection_success", formats: [ :html ])
          )
        ]
      end

      flash.now[:alert] = alert if alert
      flash.now[:notice] = notice if notice
      render turbo_stream: [
        whole_panel ? replace_panel_stream : replace_card_stream,
        *flash_notification_stream_items
      ]
    end

    # Push-login polling re-renders about once per second; replacing only this
    # item's card keeps other cards (open state, typed credentials, running QR
    # logins) intact.
    def replace_card_stream(item = @trade_republic_item)
      turbo_stream.replace(
        TradeRepublic::ConnectionCardComponent.dom_id_for(item),
        TradeRepublic::ConnectionCardComponent.new(item: item, qr_active: item.login_stage == "qr_pending")
      )
    end

    def replace_panel_stream
      turbo_stream.replace("trade-republic-providers-panel", partial: "settings/providers/trade_republic_panel")
    end

    # Connecting the same Trade Republic account through a second item would
    # import its accounts twice.
    def account_id_from(result)
      result.data.dig("account", "brokerage_account_id").presence
    end

    def other_active_trade_republic_items
      Current.family.trade_republic_items.active.where.not(id: @trade_republic_item.id)
    end

    # trade_republic_accounts rows only exist once the importer's first sync
    # runs, so checking only those would let a second item finish login for
    # the same account in the gap before that job runs (or truly
    # concurrently). brokerage_account_id is written on the item itself the
    # moment login succeeds and is backed by a unique index, so this is an
    # early, user-facing check; the index (see discard_duplicate_connection!
    # callers) is what actually closes the race.
    def duplicate_connection?(result)
      account_id = account_id_from(result)
      return false if account_id.blank?

      other_active_trade_republic_items.exists?(brokerage_account_id: account_id) ||
        other_active_trade_republic_items
          .joins(:trade_republic_accounts)
          .where(trade_republic_accounts: { trade_republic_account_id: [ account_id, "cash:#{account_id}" ] })
          .exists?
    end

    def accept_login_result!(continuation, result)
      outcome = :superseded
      discarded_generation = nil
      accepted_generation = nil
      with_login_continuation(continuation) do
        item = @trade_republic_item
        account_id = account_id_from(result)
        session = result.data["session_txt"].presence
        unless account_id && session
          raise Provider::TradeRepublicClient::MalformedResponse, "Trade Republic did not return an authenticated brokerage account."
        end
        item.check_brokerage_identity!(account_id)

        begin
          unless duplicate_connection?(result)
            # Roll back a unique-index conflict at a savepoint without releasing
            # the item lock or clearing a challenge from a subsequent login.
            item.class.transaction(requires_new: true) do
              item.session_blob_will_change!
              item.update!(session_blob: session, pending_login_state: nil, status: :good, brokerage_account_id: account_id)
            end
            accepted_generation = item.auth_generation
            outcome = :accepted
            next
          end
        rescue ActiveRecord::RecordNotUnique
          item.reload
        end

        if item.session_configured? || item.brokerage_account_id.present? || item.trade_republic_accounts.exists?
          raise TradeRepublicItem::AccountIdentityMismatch, "This Trade Republic account is already connected to another item."
        end
        item.update!(pending_login_state: nil, status: :requires_update, scheduled_for_deletion: true)
        discarded_generation = item.auth_generation
        outcome = :duplicate
      end
      enqueue_discarded_duplicate!(discarded_generation) if discarded_generation
      return :superseded if accepted_generation && !schedule_authenticated_sync(accepted_generation)

      outcome
    end

    def enqueue_discarded_duplicate!(generation)
      item = @trade_republic_item
      return unless DestroyJob.perform_later(item) == false

      restore_discarded_duplicate!(item, generation)
    rescue StandardError
      restore_discarded_duplicate!(item, generation)
      raise
    end

    def restore_discarded_duplicate!(item, generation)
      item.with_lock do
        item.update_column(:scheduled_for_deletion, false) if item.auth_generation == generation
      end
    end

    def schedule_authenticated_sync(generation)
      @trade_republic_item.with_auth_generation(generation) do
        item = @trade_republic_item
        item.sync_later if item.ready_for_sync? && !item.syncing?
      end
    end

    # Only the add-connection form's own unsaved item should replace its blank
    # default; an existing item failing update/login keeps the add form blank.
    def render_panel_error(message)
      render_provider_panel("trade_republic", alert: message, fallback_path: settings_providers_path(anchor: "trade-republic"),
                            new_item: (@trade_republic_item if @trade_republic_item&.new_record?))
    end

    def render_qr_login_error(error, continuation:, status: :unprocessable_entity, retryable: false)
      progress = error.pending_login_b64 if error.respond_to?(:pending_login_b64)
      return render_superseded_qr_login(status: status) unless save_login_progress!(continuation, progress)

      capture_login_poll_error(error, login: "QR", retryable: retryable)
      render json: { error: error.message, retryable: retryable }, status: status
    end

    # The background poller lives on the card, so re-rendering the card for it
    # would restart its timeout and poll immediately. The manual Turbo form
    # needs the card back as feedback.
    def login_poll_response(poller_status)
      request.xhr? ? head(poller_status) : yield
    end

    def capture_login_poll_error(error, login:, retryable:)
      # Provider messages may contain authentication material.
      detail = error.class.name
      DebugLogEntry.capture(
        category: "sync",
        level: retryable ? "info" : "warn",
        message: "Trade Republic #{login} login poll failed for item #{@trade_republic_item.id} " \
                 "(#{retryable ? "retryable" : "fatal"}): #{detail}",
        source: "trade_republic",
        family: Current.family,
        provider_key: "trade_republic"
      )
    end

    def update_if_auth_current!(generation, **attributes)
      @trade_republic_item.with_auth_generation(generation) { @trade_republic_item.update!(attributes) }
    end

    def render_web_login_error(message, whole_panel: false)
      if turbo_panel_request?
        render_login_panel(alert: message, whole_panel: whole_panel)
      else
        redirect_to settings_providers_path(anchor: "trade-republic"), alert: message, status: :see_other
      end
    end

    def render_superseded_web_login
      if turbo_panel_request?
        head :conflict
      else
        redirect_to settings_providers_path(anchor: "trade-republic"), status: :see_other
      end
    end

    def render_superseded_push_login(continuation)
      return head :conflict unless continuation

      # Preserve the no-content poll response for already admitted requests.
      response.headers["X-Trade-Republic-Login-Superseded"] = "true"
      head :no_content
    end

    def capture_login_continuation(kind)
      item = @trade_republic_item
      generation = item.capture_auth_generation
      ref = params[:challenge_ref]
      [ generation, kind, ref ] if !item.scheduled_for_deletion? && matches_login_challenge_ref?(kind, ref)
    end

    def matches_login_challenge_ref?(kind, supplied)
      expected = @trade_republic_item.login_challenge_ref(kind)
      supplied.is_a?(String) && expected && ActiveSupport::SecurityUtils.secure_compare(supplied, expected)
    end

    def with_login_continuation(continuation)
      return false unless continuation

      generation, kind, ref = continuation
      @trade_republic_item.with_auth_generation(generation) do
        return false unless matches_login_challenge_ref?(kind, ref)

        yield
      end
    end

    def update_login_continuation!(continuation, **attributes)
      with_login_continuation(continuation) { @trade_republic_item.update!(attributes) }
    end

    def save_login_progress!(continuation, pending)
      with_login_continuation(continuation) do
        @trade_republic_item.update!(pending_login_state: pending) if pending.present?
      end
    end

    def render_superseded_qr_login(status: :conflict)
      render json: { error: t("trade_republic_items.poll_qr_login.no_pending_login"), retryable: false }, status: status
    end
end
