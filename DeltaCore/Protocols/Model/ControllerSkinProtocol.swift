//
//  ControllerSkinProtocol.swift
//  DeltaCore
//
//  Created by Riley Testut on 10/13/16.
//  Copyright © 2016 Riley Testut. All rights reserved.
//

import UIKit

public protocol ControllerSkinProtocol
{
    var name: String { get }
    var identifier: String { get }
    var gameType: GameType { get }
    var isDebugModeEnabled: Bool { get }
    
    func supports(_ traits: ControllerSkin.Traits) -> Bool
    
    func image(for traits: ControllerSkin.Traits, preferredSize: ControllerSkin.Size) -> UIImage?
    func thumbstick(for item: ControllerSkin.Item, traits: ControllerSkin.Traits, preferredSize: ControllerSkin.Size) -> (UIImage, CGSize)?
    
    func items(for traits: ControllerSkin.Traits) -> [ControllerSkin.Item]?
    
    func isTranslucent(for traits: ControllerSkin.Traits) -> Bool?
    
    func gameScreenFrame(for traits: ControllerSkin.Traits) -> CGRect?
    func screens(for traits: ControllerSkin.Traits) -> [ControllerSkin.Screen]?
    
    func aspectRatio(for traits: ControllerSkin.Traits) -> CGSize?
    func contentSize(for traits: ControllerSkin.Traits) -> CGSize?
    
    func menuInsets(for traits: ControllerSkin.Traits) -> UIEdgeInsets?
    
    func supportedTraits(for traits: ControllerSkin.Traits) -> ControllerSkin.Traits?
    
    func switchView(for item: ControllerSkin.Item, traits: ControllerSkin.Traits, onImageSize: CGSize, offImageSize: CGSize) -> (UIImage?, UIImage?)?
}

public extension ControllerSkinProtocol
{
    func supportedTraits(for traits: ControllerSkin.Traits) -> ControllerSkin.Traits?
    {
        var traits = traits
        
        while !self.supports(traits)
        {
            if traits.device == .iphone
            {
                switch traits.displayType
                {
                case .duo:
                    // Manic skins that ship `duo` never get here. Delta skins don't have it,
                    // so try the layout for this Duo screen before the existing iPad fallback.
                    traits.displayType = isPhoneDuoOuter ? .outer : .inner
                case .inner:
                    traits.displayType = .outer
                    if self.supports(traits)
                    {
                        return traits
                    }
                    traits.device = .ipad
                    traits.displayType = .standard
                case .outer:
                    traits.device = .ipad
                    traits.displayType = .standard
                case .edgeToEdge:
                    traits.displayType = .standard
                case .standard, .splitView, .cover:
                    return nil
                }
            }
            else if traits.device == .ipad
            {
                traits.device = .iphone
                traits.displayType = .edgeToEdge
            }
            else
            {
                return nil
            }
        }
        
        return traits
    }
    
    func gameScreenFrame(for traits: DeltaCore.ControllerSkin.Traits) -> CGRect?
    {
        return self.screens(for: traits)?.first?.outputFrame
    }
}

public func ==(lhs: ControllerSkinProtocol?, rhs: ControllerSkinProtocol?) -> Bool
{
    return lhs?.identifier == rhs?.identifier
}

public func !=(lhs: ControllerSkinProtocol?, rhs: ControllerSkinProtocol?) -> Bool
{
    return !(lhs == rhs)
}

public func ~=(pattern: ControllerSkinProtocol?, value: ControllerSkinProtocol?) -> Bool
{
    return pattern == value
}
