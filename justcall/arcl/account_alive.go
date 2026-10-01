package arcl

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"
)

var ErrAccountAliveDisconnected = errors.New("AccountAlive server invalidated the account session")

type AccountAliveClient struct {
	Endpoints        []string
	CAPath           string
	DialTimeout      time.Duration
	RPCTimeout       time.Duration
	KeepAliveTimeout time.Duration
	RetryDelay       time.Duration
	OnNotification   func(string)
	OnStateChange    func(string, error)

	mu       sync.RWMutex
	endpoint string
	lastErr  error
}

func NewAccountAliveClient(caPath string) *AccountAliveClient {
	return &AccountAliveClient{
		Endpoints: append([]string(nil), DefaultAccountAliveEndpoints...), CAPath: caPath,
		DialTimeout: 8 * time.Second, RPCTimeout: 8 * time.Second,
		KeepAliveTimeout: 210 * time.Second, RetryDelay: 2 * time.Second,
	}
}

func (c *AccountAliveClient) Run(ctx context.Context, accountSession, token, mainAccount string) error {
	if accountSession == "" {
		return errors.New("AccountAlive account session is empty")
	}
	if token == "" {
		return errors.New("AccountAlive token is empty")
	}
	if mainAccount == "" {
		return errors.New("AccountAlive main account is empty")
	}
	if len(c.Endpoints) == 0 {
		return errors.New("AccountAlive endpoint list is empty")
	}
	if c.CAPath == "" {
		return errors.New("AccountAlive CA path is empty")
	}
	next := 0
	for {
		cycleErrors := make([]error, 0, len(c.Endpoints))
		for range len(c.Endpoints) {
			if err := ctx.Err(); err != nil {
				return err
			}
			endpoint := c.Endpoints[next%len(c.Endpoints)]
			next++
			err := c.runEndpoint(ctx, endpoint, accountSession, token, mainAccount)
			if err := ctx.Err(); err != nil {
				return err
			}
			c.setState("", err)
			if errors.Is(err, ErrAccountAliveDisconnected) {
				return err // The owner must log in again with fresh credentials.
			}
			cycleErrors = append(cycleErrors, fmt.Errorf("%s: %w", endpoint, err))
		}
		c.setState("", errors.Join(cycleErrors...))
		timer := time.NewTimer(c.RetryDelay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

func (c *AccountAliveClient) Endpoint() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.endpoint
}

func (c *AccountAliveClient) LastError() error {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.lastErr
}

func (c *AccountAliveClient) runEndpoint(ctx context.Context, endpoint, accountSession, token, mainAccount string) error {
	connection, err := DialSTCPContext(ctx, endpoint, c.CAPath, c.DialTimeout)
	if err != nil {
		return err
	}
	defer connection.Close()
	stopCancel := context.AfterFunc(ctx, func() { _ = connection.Close() })
	defer stopCancel()
	if err := connection.RegisterAlive(accountSession, token, mainAccount, time.Now(), c.RPCTimeout); err != nil {
		return fmt.Errorf("register AccountAlive: %w", err)
	}
	c.setState(endpoint, nil)
	defer c.setState("", nil)
	for {
		command, err := connection.ServeAccountAlive(c.KeepAliveTimeout)
		if err != nil {
			return err
		}
		if c.OnNotification != nil && (command == CmdNotifyCalls || command == CmdNotifyDisconnect) {
			c.OnNotification(command)
		}
		if command == CmdNotifyDisconnect {
			return ErrAccountAliveDisconnected
		}
	}
}

func (c *AccountAliveClient) setState(endpoint string, err error) {
	c.mu.Lock()
	c.endpoint = endpoint
	c.lastErr = err
	c.mu.Unlock()
	if c.OnStateChange != nil {
		c.OnStateChange(endpoint, err)
	}
}
