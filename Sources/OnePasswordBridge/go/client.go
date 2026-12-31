// The SDK client and its reads (ofs-57v.2): opbridge_client_new, opbridge_client_release, opbridge_items_list,
// opbridge_item_details, opbridge_item_secret and opbridge_item_totp. Their C declarations and JSON are documented in
// Sources/COnePasswordBridge/include/opbridge.h.
//
// Every entry point decodes and validates its request, and looks up its handle, before any SDK function runs: a bad
// request is OPBRIDGE_BAD_REQUEST and nothing reached the SDK or 1Password (OnePasswordBridgeTests drive these paths
// with the real archive). Every SDK call runs under a context with the request's deadline and, because the SDK's
// desktop-app path ignores its context while 1Password's IPC library blocks, inside a goroutine the entry point stops
// waiting for at that deadline (runWithDeadline): the caller gets "timeout" and the call's late result is dropped.
package main

/*
#cgo CFLAGS: -DOPBRIDGE_CGO
#include <stdlib.h>
#include "../../COnePasswordBridge/include/opbridge.h"
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	onepassword "github.com/1password/onepassword-sdk-go"
)

// maximumDeadlineMilliseconds bounds a request's deadline: ten minutes, far above the 60 s approval window.
const maximumDeadlineMilliseconds = 600_000

// The clients the bridge holds, by handle. Each was created for its own account: the SDK loads 1Password's IPC library
// once per process, and Offstage's patch to it (patches/onepassword-sdk-go-accounts.patch, ofs-o8t) makes every
// request a client sends name that client's account, so clients of different accounts live side by side.
var (
	clientsMutex sync.Mutex
	clients             = map[uint64]*onepassword.Client{}
	nextHandle   uint64 = 1
)

// lookupClient returns the client behind a handle. 0 and unknown handles are bad requests; nothing reaches the SDK.
func lookupClient(handle C.opbridge_handle) (*onepassword.Client, error) {
	if handle == 0 {
		return nil, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "handle 0 is never a client")
	}
	clientsMutex.Lock()
	defer clientsMutex.Unlock()
	client, found := clients[uint64(handle)]
	if !found {
		return nil, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "no client with handle %d (released, or never created)", uint64(handle))
	}
	return client, nil
}

// deadline is the field every SDK request carries.
type deadline struct {
	DeadlineMilliseconds *int64 `json:"deadlineMilliseconds"`
}

// check refuses a missing or out-of-range deadline.
func (d deadline) check() error {
	if d.DeadlineMilliseconds == nil {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "deadlineMilliseconds is required")
	}
	if *d.DeadlineMilliseconds < 1 || *d.DeadlineMilliseconds > maximumDeadlineMilliseconds {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "deadlineMilliseconds must be between 1 and %d",
			maximumDeadlineMilliseconds)
	}
	return nil
}

// context returns a context that ends at the deadline. check must have passed.
func (d deadline) context() (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), time.Duration(*d.DeadlineMilliseconds)*time.Millisecond)
}

// checkText refuses an empty value, one longer than limit characters, invalid UTF-8, control characters, and
// surrounding white space. The value itself is never echoed: an account name is personal.
func checkText(field, value string, limit int) error {
	switch {
	case value == "":
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s is required", field)
	case !utf8.ValidString(value):
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s is not valid UTF-8", field)
	case utf8.RuneCountInString(value) > limit:
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s is longer than %d characters", field, limit)
	case strings.TrimSpace(value) != value:
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s has white space at an end", field)
	case strings.IndexFunc(value, unicode.IsControl) >= 0:
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s has a control character", field)
	}
	return nil
}

// checkIdentifier refuses anything but 1 to 64 ASCII letters and digits (1Password's vault and item ids).
func checkIdentifier(field, value string) error {
	if value == "" {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s is required", field)
	}
	if len(value) > 64 {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s is longer than 64 characters", field)
	}
	for _, character := range value {
		if !(character >= 'a' && character <= 'z' || character >= 'A' && character <= 'Z' || character >= '0' && character <= '9') {
			return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "%s must be ASCII letters and digits", field)
		}
	}
	return nil
}

// runWithDeadline runs work in its own goroutine and returns its result, or "timeout" when ctx ends first. A late
// result is dropped. A panic in work comes back as OPBRIDGE_PANIC, since respond's recover covers only its own
// goroutine.
func runWithDeadline[Value any](ctx context.Context, what string, work func(context.Context) (Value, error)) (Value, error) {
	type outcome struct {
		value Value
		err   error
	}
	done := make(chan outcome, 1)
	go func() {
		defer func() {
			if recovered := recover(); recovered != nil {
				done <- outcome{err: failure(C.OPBRIDGE_PANIC, "panic", "the SDK panicked while %s", what)}
			}
		}()
		value, err := work(ctx)
		done <- outcome{value: value, err: err}
	}()
	select {
	case result := <-done:
		return result.value, result.err
	case <-ctx.Done():
		var zero Value
		return zero, failure(C.OPBRIDGE_FAILED, "timeout", "1Password did not answer in time while %s", what)
	}
}

// isLibraryLoadError tells whether NewClient failed because 1Password's IPC library could not be found or loaded: the
// messages of internal.find1PasswordLibPath and internal.loadCore.
func isLibraryLoadError(err error) bool {
	text := err.Error()
	return strings.Contains(text, "1Password desktop application not found") || strings.Contains(text, "failed to open library") ||
		strings.Contains(text, "failed to load send_message") || strings.Contains(text, "failed to load free_message")
}

// sanitized is an SDK message fit for an error object: control characters replaced, at most 300 characters.
func sanitized(text string) string {
	text = strings.Map(func(character rune) rune {
		if unicode.IsControl(character) {
			return ' '
		}
		return character
	}, strings.ToValidUTF8(text, "?"))
	if utf8.RuneCountInString(text) > 300 {
		text = string([]rune(text)[:300]) + "..."
	}
	return text
}

// stepError marks which SDK call of a bridge call failed: listing the vaults, or listing one vault's items (by its
// position among the vaults, never its name or id). Its text is the SDK error's own.
type stepError struct {
	step   string
	vault  int
	vaults int
	err    error
}

func (e *stepError) Error() string { return e.err.Error() }
func (e *stepError) Unwrap() error { return e.err }

// detailWords are the words errorDetail looks for in an SDK message: what a failure in the SDK's core or 1Password's
// IPC library could say about itself. Only the words found are reported, never the message.
var detailWords = []string{
	"timeout", "timed out", "deadline", "cancel", "lock", "denied", "unauthori", "authori", "permission", "busy",
	"concurren", "in progress", "already", "another", "rate", "limit", "invalid", "not found", "channel", "connection",
	"closed", "dropped", "serializ", "json", "unexpected", "eof", "internal", "panic", "expired", "session", "client id",
	"too many", "pipe", "reset", "vault", "account",
}

// stepNames name the bridge calls in an error's detail.
var stepNames = map[string]string{
	"creating a client":               "client-new",
	"listing items":                   "items-list",
	"reading an item's details":       "item-details",
	"reading an item's password":      "item-secret",
	"reading an item's one-time code": "item-totp",
}

// returnCode is the return code of 1Password's IPC library when the SDK's message reports one ("... mention the return
// code: -9"), or "".
func returnCode(text string) string {
	const marker = "return code: "
	index := strings.Index(text, marker)
	if index < 0 {
		return ""
	}
	rest := text[index+len(marker):]
	end := 0
	for end < len(rest) && (rest[end] >= '0' && rest[end] <= '9' || end == 0 && rest[end] == '-') {
		end++
	}
	if _, err := strconv.Atoi(rest[:end]); err != nil {
		return ""
	}
	return rest[:end]
}

// errorDetail describes an SDK error without its text, which may name an item, a vault, an account or a website, so a
// failure can be told apart in logs and the dev probe (ofs-cel): the step that failed, the Go types of the error and of
// each error it wraps, the IPC library's return code when the SDK reported one, and which of detailWords the message
// contains (left out for a call that reads a secret, whose message could quote part of the response). Space-separated
// key=value tokens, for example "step=items-list vault=2/3 sdk_error=*errors.errorString words=busy".
func errorDetail(err error, what string, carriesSecret bool) string {
	step := stepNames[what]
	if step == "" {
		step = "other"
	}
	parts := []string{"step=" + step}
	var marked *stepError
	if errors.As(err, &marked) {
		parts[0] = "step=" + marked.step
		if marked.vaults > 0 {
			parts = append(parts, fmt.Sprintf("vault=%d/%d", marked.vault, marked.vaults))
		}
		err = marked.err
	}
	types := []string{}
	for wrapped := err; wrapped != nil && len(types) < 4; wrapped = errors.Unwrap(wrapped) {
		types = append(types, fmt.Sprintf("%T", wrapped))
	}
	parts = append(parts, "sdk_error="+strings.Join(types, ">"))
	text := err.Error()
	if code := returnCode(text); code != "" {
		parts = append(parts, "ipc_return_code="+code)
	}
	if !carriesSecret {
		lower := strings.ToLower(text)
		found := []string{}
		for _, word := range detailWords {
			if strings.Contains(lower, word) {
				found = append(found, strings.ReplaceAll(word, " ", "_"))
			}
		}
		if len(found) > 0 {
			parts = append(parts, "words="+strings.Join(found, ","))
		}
	}
	return strings.Join(parts, " ")
}

// classify turns an SDK error into the bridge's error object, with errorDetail as its detail. carriesSecret: the call
// reads a secret, so a message the bridge cannot classify is withheld (an SDK decoding error could quote part of the
// response).
func classify(ctx context.Context, err error, what string, carriesSecret bool) error {
	var own *bridgeError
	if errors.As(err, &own) {
		return own
	}
	classified := classifyCode(ctx, err, what, carriesSecret)
	classified.detail = errorDetail(err, what, carriesSecret)
	return classified
}

// classifyCode picks the error object's code and message for an SDK error.
func classifyCode(ctx context.Context, err error, what string, carriesSecret bool) *bridgeError {
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return failure(C.OPBRIDGE_FAILED, "timeout", "1Password did not answer in time while %s", what)
	}
	var expired *onepassword.DesktopSessionExpiredError
	var authExpired *onepassword.AuthExpiredError
	var limited *onepassword.RateLimitExceededError
	text := err.Error()
	lower := strings.ToLower(text)
	switch {
	case errors.As(err, &expired), errors.As(err, &authExpired),
		strings.Contains(lower, "invalid client id"), strings.Contains(lower, "denied authorization"),
		strings.Contains(lower, `"name":"desktopsessionexpired"`), strings.Contains(lower, `"name":"authexpired"`):
		return failure(C.OPBRIDGE_FAILED, "needs-approval", "%s", sanitized(text))
	case errors.As(err, &limited):
		return failure(C.OPBRIDGE_FAILED, "rate-limited", "%s", sanitized(text))
	case isLibraryLoadError(err), strings.Contains(lower, "connection channel is closed"),
		strings.Contains(lower, "unexpectedly dropped"):
		return failure(C.OPBRIDGE_FAILED, "unavailable", "%s", sanitized(text))
	case strings.Contains(lower, "not found"), strings.Contains(lower, "notfound"):
		return failure(C.OPBRIDGE_FAILED, "not-found", "%s", sanitized(text))
	case carriesSecret:
		return failure(C.OPBRIDGE_FAILED, "failed", "1Password failed while %s (the SDK's message is withheld from a secret read)", what)
	default:
		return failure(C.OPBRIDGE_FAILED, "failed", "%s", sanitized(text))
	}
}

// MARK: Client

type clientRequest struct {
	Account            string `json:"account"`
	IntegrationName    string `json:"integrationName"`
	IntegrationVersion string `json:"integrationVersion"`
	deadline
}

func (r clientRequest) check() error {
	if err := checkText("account", r.Account, 256); err != nil {
		return err
	}
	if err := checkText("integrationName", r.IntegrationName, 64); err != nil {
		return err
	}
	if err := checkText("integrationVersion", r.IntegrationVersion, 32); err != nil {
		return err
	}
	return r.deadline.check()
}

func newClient(request *C.char, outHandle *C.opbridge_handle) (any, error) {
	if outHandle == nil {
		return nil, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "out_handle is NULL")
	}
	var parsed clientRequest
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	if err := parsed.check(); err != nil {
		return nil, err
	}
	// From here on the SDK runs: this is the call that asks 1Password. Each account gets its own client and approval.
	ctx, cancel := parsed.deadline.context()
	defer cancel()
	client, err := runWithDeadline(ctx, "creating a client", func(ctx context.Context) (*onepassword.Client, error) {
		return onepassword.NewClient(ctx, onepassword.WithDesktopAppIntegration(parsed.Account),
			onepassword.WithIntegrationInfo(parsed.IntegrationName, parsed.IntegrationVersion))
	})
	if err != nil {
		return nil, classify(ctx, err, "creating a client", false)
	}
	clientsMutex.Lock()
	handle := nextHandle
	nextHandle++
	clients[handle] = client
	clientsMutex.Unlock()
	*outHandle = C.opbridge_handle(handle)
	return map[string]uint64{"handle": handle}, nil
}

//export opbridge_client_new
func opbridge_client_new(request *C.char, outHandle *C.opbridge_handle, response **C.char) C.opbridge_status {
	if outHandle != nil {
		*outHandle = 0
	}
	return respond(response, func() (any, error) { return newClient(request, outHandle) })
}

//export opbridge_client_release
func opbridge_client_release(handle C.opbridge_handle) C.opbridge_status {
	if handle == 0 {
		return C.OPBRIDGE_BAD_REQUEST
	}
	clientsMutex.Lock()
	defer clientsMutex.Unlock()
	if _, found := clients[uint64(handle)]; !found {
		return C.OPBRIDGE_BAD_REQUEST
	}
	delete(clients, uint64(handle))
	return C.OPBRIDGE_OK
}

// MARK: Items

type website struct {
	URL              string `json:"url"`
	Label            string `json:"label"`
	AutofillBehavior string `json:"autofillBehavior"`
}

func websitesOf(sites []onepassword.Website) []website {
	result := make([]website, 0, len(sites))
	for _, site := range sites {
		result = append(result, website{URL: site.URL, Label: site.Label, AutofillBehavior: string(site.AutofillBehavior)})
	}
	return result
}

// listedCategory: only Login and Password items are listed or read; they are the ones with websites to fill.
func listedCategory(category onepassword.ItemCategory) bool {
	return category == onepassword.ItemCategoryLogin || category == onepassword.ItemCategoryPassword
}

type itemOverview struct {
	VaultID  string    `json:"vaultId"`
	ItemID   string    `json:"itemId"`
	Title    string    `json:"title"`
	Category string    `json:"category"`
	Websites []website `json:"websites"`
}

type itemList struct {
	Vaults int            `json:"vaults"`
	Items  []itemOverview `json:"items"`
}

func listItems(client C.opbridge_handle, request *C.char) (any, error) {
	var parsed deadline
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	if err := parsed.check(); err != nil {
		return nil, err
	}
	sdkClient, err := lookupClient(client)
	if err != nil {
		return nil, err
	}
	ctx, cancel := parsed.context()
	defer cancel()
	const what = "listing items"
	list, err := runWithDeadline(ctx, what, func(ctx context.Context) (itemList, error) {
		vaults, err := sdkClient.Vaults().List(ctx)
		if err != nil {
			return itemList{}, &stepError{step: "vaults-list", err: err}
		}
		result := itemList{Vaults: len(vaults), Items: []itemOverview{}}
		active := onepassword.NewItemListFilterTypeVariantByState(&onepassword.ItemListFilterByStateInner{Active: true})
		for index, vault := range vaults {
			if ctx.Err() != nil {
				return itemList{}, ctx.Err()
			}
			overviews, err := sdkClient.Items().List(ctx, vault.ID, active)
			if err != nil {
				return itemList{}, &stepError{step: "items-list", vault: index + 1, vaults: len(vaults), err: err}
			}
			for _, overview := range overviews {
				if !listedCategory(overview.Category) {
					continue
				}
				result.Items = append(result.Items, itemOverview{VaultID: overview.VaultID, ItemID: overview.ID,
					Title: overview.Title, Category: string(overview.Category), Websites: websitesOf(overview.Websites)})
			}
		}
		return result, nil
	})
	if err != nil {
		return nil, classify(ctx, err, what, false)
	}
	return list, nil
}

//export opbridge_items_list
func opbridge_items_list(client C.opbridge_handle, request *C.char, response **C.char) C.opbridge_status {
	return respond(response, func() (any, error) { return listItems(client, request) })
}

type itemRequest struct {
	VaultID string `json:"vaultId"`
	ItemID  string `json:"itemId"`
	deadline
}

func (r itemRequest) check() error {
	if err := checkIdentifier("vaultId", r.VaultID); err != nil {
		return err
	}
	if err := checkIdentifier("itemId", r.ItemID); err != nil {
		return err
	}
	return r.deadline.check()
}

// getItem reads one item under the request's deadline. The SDK decrypts the whole item into this process (Go cannot
// zero its strings); only what each call needs leaves the bridge.
func getItem(client C.opbridge_handle, request itemRequest, what string, carriesSecret bool) (onepassword.Item, error) {
	sdkClient, err := lookupClient(client)
	if err != nil {
		return onepassword.Item{}, err
	}
	ctx, cancel := request.context()
	defer cancel()
	item, err := runWithDeadline(ctx, what, func(ctx context.Context) (onepassword.Item, error) {
		return sdkClient.Items().Get(ctx, request.VaultID, request.ItemID)
	})
	if err != nil {
		return onepassword.Item{}, classify(ctx, err, what, carriesSecret)
	}
	if !listedCategory(item.Category) {
		return onepassword.Item{}, failure(C.OPBRIDGE_FAILED, "not-found", "the item is not a Login or Password item")
	}
	return item, nil
}

type itemDetails struct {
	VaultID     string    `json:"vaultId"`
	ItemID      string    `json:"itemId"`
	Title       string    `json:"title"`
	Category    string    `json:"category"`
	Websites    []website `json:"websites"`
	Username    *string   `json:"username,omitempty"`
	HasPassword bool      `json:"hasPassword"`
	HasTOTP     bool      `json:"hasTotp"`
}

// The ids 1Password gives the built-in fields of Login and Password items.
const (
	usernameFieldID = "username"
	passwordFieldID = "password"
)

func readItemDetails(client C.opbridge_handle, request *C.char) (any, error) {
	var parsed itemRequest
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	if err := parsed.check(); err != nil {
		return nil, err
	}
	item, err := getItem(client, parsed, "reading an item's details", false)
	if err != nil {
		return nil, err
	}
	details := itemDetails{VaultID: item.VaultID, ItemID: item.ID, Title: item.Title, Category: string(item.Category),
		Websites: websitesOf(item.Websites)}
	for _, field := range item.Fields {
		switch {
		case field.ID == usernameFieldID && field.FieldType != onepassword.ItemFieldTypeConcealed && details.Username == nil:
			username := field.Value
			details.Username = &username
		case field.ID == passwordFieldID && field.FieldType == onepassword.ItemFieldTypeConcealed:
			details.HasPassword = true
		case field.FieldType == onepassword.ItemFieldTypeTOTP:
			details.HasTOTP = true
		}
	}
	return details, nil
}

//export opbridge_item_details
func opbridge_item_details(client C.opbridge_handle, request *C.char, response **C.char) C.opbridge_status {
	return respond(response, func() (any, error) { return readItemDetails(client, request) })
}

type secretRequest struct {
	VaultID string `json:"vaultId"`
	ItemID  string `json:"itemId"`
	Field   string `json:"field"`
	deadline
}

type itemSecret struct {
	Websites []website `json:"websites"`
	// Value is base64 in the JSON (encoding/json's form for []byte).
	Value []byte `json:"value"`
}

func readItemSecret(client C.opbridge_handle, request *C.char) (any, error) {
	var parsed secretRequest
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	item := itemRequest{VaultID: parsed.VaultID, ItemID: parsed.ItemID, deadline: parsed.deadline}
	if err := item.check(); err != nil {
		return nil, err
	}
	if parsed.Field != passwordFieldID {
		return nil, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "field must be \"password\"")
	}
	read, err := getItem(client, item, "reading an item's password", true)
	if err != nil {
		return nil, err
	}
	for _, field := range read.Fields {
		if field.ID == passwordFieldID && field.FieldType == onepassword.ItemFieldTypeConcealed {
			return itemSecret{Websites: websitesOf(read.Websites), Value: []byte(field.Value)}, nil
		}
	}
	return nil, failure(C.OPBRIDGE_FAILED, "not-found", "the item has no password field")
}

//export opbridge_item_secret
func opbridge_item_secret(client C.opbridge_handle, request *C.char, response **C.char) C.opbridge_status {
	return respond(response, func() (any, error) { return readItemSecret(client, request) })
}

type itemCode struct {
	Websites []website `json:"websites"`
	// Code is base64 in the JSON.
	Code          []byte `json:"code"`
	PeriodSeconds int    `json:"periodSeconds"`
}

// totpPeriod reads the period from a one-time-password field's otpauth URI: 30 seconds when it names none or cannot
// be read. Only the number leaves the bridge.
func totpPeriod(uri string) int {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Scheme != "otpauth" {
		return 30
	}
	period, err := strconv.Atoi(parsed.Query().Get("period"))
	if err != nil || period < 1 || period > 3600 {
		return 30
	}
	return period
}

func readItemTOTP(client C.opbridge_handle, request *C.char) (any, error) {
	var parsed itemRequest
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	if err := parsed.check(); err != nil {
		return nil, err
	}
	item, err := getItem(client, parsed, "reading an item's one-time code", true)
	if err != nil {
		return nil, err
	}
	for _, field := range item.Fields {
		if field.FieldType != onepassword.ItemFieldTypeTOTP {
			continue
		}
		if field.Details == nil || field.Details.Type != onepassword.ItemFieldDetailsTypeVariantOTP {
			break
		}
		otp := field.Details.OTP()
		if otp == nil || otp.Code == nil || otp.ErrorMessage != nil {
			break
		}
		return itemCode{Websites: websitesOf(item.Websites), Code: []byte(*otp.Code), PeriodSeconds: totpPeriod(field.Value)}, nil
	}
	for _, field := range item.Fields {
		if field.FieldType == onepassword.ItemFieldTypeTOTP {
			return nil, failure(C.OPBRIDGE_FAILED, "totp-failed", "1Password could not compute the item's one-time code")
		}
	}
	return nil, failure(C.OPBRIDGE_FAILED, "not-found", "the item has no one-time password field")
}

//export opbridge_item_totp
func opbridge_item_totp(client C.opbridge_handle, request *C.char, response **C.char) C.opbridge_status {
	return respond(response, func() (any, error) { return readItemTOTP(client, request) })
}
